import unittest
from unittest.mock import patch

from controller import hook


class Readiness(unittest.TestCase):
    def setUp(self):
        self.pod = {"metadata": {"namespace": "test", "uid": "unique"},
                    "spec": {"nodeName": "a", "volumes": [
                        {"persistentVolumeClaim": {"claimName": n}} for n in ["one", "two"]]},
                    "status": {"initContainerStatuses": [
                        {"name": "wait-for-longhorn", "state": {"running": {}}}]}}
        self.engines = [{"spec": {"active": True}, "status": {
            "currentState": "running", "replicaModeMap": {"one": "RW", "two": "RW"}}}]
        self.replicas = [{"metadata": {"name": n}, "spec": {"nodeID": n, "healthyAt": "now"},
                          "status": {"currentState": "running"}} for n in ["one", "two"]]

    def test_distinct(self):
        self.assertTrue(hook.placed(2, self.engines, self.replicas))
        self.replicas[1]["spec"]["nodeID"] = "one"
        self.assertFalse(hook.placed(2, self.engines, self.replicas))

    def test_rebuilding(self):
        self.engines[0]["status"]["replicaModeMap"]["one"] = "WO"
        self.assertFalse(hook.placed(2, self.engines, self.replicas))

    @patch.object(hook, "check")
    def test_startup(self, check):
        check.side_effect = [True, False, True, True]
        self.assertEqual(hook.sync(self.pod)["annotations"][hook.KEY], "waiting")
        self.assertEqual(hook.sync(self.pod)["annotations"][hook.KEY], "unique")
        self.pod["status"]["conditions"] = [{"type": "Initialized", "status": "True"}]
        self.assertEqual(hook.sync(self.pod), {})

    @patch.object(hook, "check")
    def test_previous_attachment(self, check):
        self.pod["status"] = {}
        self.assertEqual(hook.sync(self.pod)["annotations"][hook.KEY], "waiting")
        check.assert_not_called()

    @patch.object(hook, "get")
    def test_wrong_node(self, get):
        get.side_effect = [
            {"metadata": {"uid": "id"}, "spec": {"storageClassName": "longhorn-standard",
             "accessModes": ["ReadWriteOnce"], "volumeName": "pv"}, "status": {"phase": "Bound"}},
            {"spec": {"csi": {"driver": "driver.longhorn.io", "volumeHandle": "vol"},
                      "claimRef": {"uid": "id"}}},
            {"spec": {"numberOfReplicas": 2}, "status": {"currentNodeID": "old",
             "state": "attached", "robustness": "healthy"}}]
        self.assertFalse(hook.check("test", "one", "new"))

    def test_degraded_grace(self):
        now = hook.datetime.fromisoformat("2026-12-14T01:00:00Z")
        old = "2026-12-14T00:50:00Z"
        recent = "2026-12-14T00:50:01Z"
        volume = {"spec": {"numberOfReplicas": 3}, "status": {
            "state": "attached", "robustness": "degraded", "lastDegradedAt": old}}
        self.assertEqual(hook.required_copies(volume, 3, old, now), 2)
        for ts in (None, "", "invalid", recent, "2026-12-14T02:00:00Z"):
            self.assertIsNone(hook.required_copies(volume, 3, ts, now))
        volume["status"]["lastDegradedAt"] = recent
        self.assertIsNone(hook.required_copies(volume, 3, old, now))
        volume["status"]["lastDegradedAt"] = old
        for count in (1, 2):
            volume["spec"]["numberOfReplicas"] = count
            self.assertIsNone(hook.required_copies(volume, count, old, now))
        volume["spec"]["numberOfReplicas"] = 3
        for robustness in ("faulted", "unknown"):
            volume["status"]["robustness"] = robustness
            self.assertIsNone(hook.required_copies(volume, 3, old, now))
        volume["status"]["robustness"] = "healthy"
        self.assertEqual(hook.required_copies(volume, 3, None, now), 3)
        volume["status"]["restoreRequired"] = True
        self.assertIsNone(hook.required_copies(volume, 3, old, now))
