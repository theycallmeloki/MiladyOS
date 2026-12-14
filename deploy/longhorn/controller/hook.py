"""Opt-in Metacontroller sync hook. Only the decorator writes Pod annotations."""
import json
import ssl
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote
from urllib.request import Request, urlopen

SA = Path("/var/run/secrets/kubernetes.io/serviceaccount")
LH = "/apis/longhorn.io/v1beta2/namespaces/longhorn-system/"
KEY = "storage.miladyos.io/ready"
COUNTS = {"longhorn-critical": 3, "longhorn-standard": 2, "longhorn-scratch": 1}


def get(path):
    token = (SA / "token").read_text().strip()
    req = Request("https://kubernetes.default.svc" + path,
                  headers={"Authorization": "Bearer " + token})
    with urlopen(req, context=TLS, timeout=3) as response:
        return json.load(response)


def placed(count, engines, replicas):
    nodes = {r["metadata"]["name"]: r["spec"]["nodeID"] for r in replicas
             if r["status"]["currentState"] == "running" and r["spec"].get("nodeID")
             and r["spec"].get("healthyAt") and not r["spec"].get("failedAt")
             and not r["metadata"].get("deletionTimestamp")}
    for engine in engines:
        if engine["status"]["currentState"] != "running" or not engine["spec"].get("active"):
            continue
        modes = engine["status"].get("replicaModeMap") or {}
        if len({nodes[k] for k, mode in modes.items() if k in nodes and mode == "RW"}) >= count:
            return True
    return False


def past_grace(start, now):
    try:
        seconds = (now - datetime.fromisoformat(start)).total_seconds()
        return seconds >= 600
    except (TypeError, ValueError):
        return False


def required_copies(volume, count, started, now):
    status = volume["status"]
    if (status["state"] != "attached" or volume["spec"]["numberOfReplicas"] != count
            or volume.get("metadata", {}).get("deletionTimestamp")
            or status.get("restoreRequired") or status.get("isStandby")
            or volume["spec"].get("salvageRequested")):
        return None
    if status["robustness"] == "healthy":
        return count
    # Never lower a standard or scratch tier's threshold. Require both a
    # sustained degradation and a mounted, waiting consumer for ten minutes.
    if (count == 3 and status["robustness"] == "degraded"
            and past_grace(started, now) and past_grace(status.get("lastDegradedAt"), now)):
        return 2
    return None


def check(namespace, name, node, started=None):
    pvc = get(f"/api/v1/namespaces/{namespace}/persistentvolumeclaims/{name}")
    count = COUNTS.get(pvc["spec"].get("storageClassName"))
    if not count or pvc["status"]["phase"] != "Bound" or pvc["metadata"].get("deletionTimestamp"):
        return False
    pv = get("/api/v1/persistentvolumes/" + pvc["spec"]["volumeName"])
    csi = pv["spec"].get("csi", {})
    if (csi.get("driver") != "driver.longhorn.io" or
            pv["spec"]["claimRef"]["uid"] != pvc["metadata"]["uid"]):
        return False
    handle = quote(csi["volumeHandle"], safe="")
    volume = get(LH + "volumes/" + handle)
    minimum = required_copies(volume, count, started, datetime.now(timezone.utc))
    if minimum is None:
        return False
    if "ReadWriteMany" not in pvc["spec"]["accessModes"] and volume["status"].get("currentNodeID") != node:
        return False
    selector = "?labelSelector=longhornvolume%3D" + handle
    return placed(minimum, get(LH + "engines" + selector)["items"],
                  get(LH + "replicas" + selector)["items"])


def sync(pod):
    meta = pod["metadata"]
    if meta.get("deletionTimestamp") or any(
            c["type"] == "Initialized" and c["status"] == "True"
            for c in pod.get("status", {}).get("conditions", [])):
        return {}
    claims = [v["persistentVolumeClaim"]["claimName"] for v in pod["spec"]["volumes"]
              if "persistentVolumeClaim" in v]
    # Wait until kubelet has mounted this Pod's volumes. A previous consumer
    # can still own a healthy RWO attachment while this Pod is Pending.
    running = next((i["state"]["running"] for i in pod.get("status", {}).get("initContainerStatuses", [])
                    if i["name"] == "wait-for-longhorn" and "running" in i["state"]), None)
    ready = running is not None and claims and all(
        check(meta["namespace"], name, pod["spec"]["nodeName"], running.get("startedAt"))
        for name in claims)
    return {"annotations": {KEY: meta["uid"] if ready else "waiting"}, "resyncAfterSeconds": 10}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/sync":
            return self.send_error(404)
        try:
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            data = json.dumps(sync(payload["object"])).encode()
        except Exception as e:
            self.log_error("sync failed %s", type(e).__name__)
            return self.send_error(503)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    TLS = ssl.create_default_context(cafile=str(SA / "ca.crt"))
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
