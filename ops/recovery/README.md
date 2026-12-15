# MiladyOS recovery

## After loss of power

Check the age of the Argo CD refresh and the node conditions first. A cached Healthy status can persist when the application controller cannot run.

```sh
kubectl get nodes
kubectl -n argocd get pods -l app.kubernetes.io/name=argocd-application-controller
kubectl -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,ASOF:.status.reconciledAt
kubectl -n longhorn-system get nodes.longhorn.io,volumes.longhorn.io,backuptargets.longhorn.io
kubectl -n clive get clusters.postgresql.cnpg.io,pods
curl -fsS https://wiki.clive.technology/api/health
```

If a worker stays down, inspect Talos machine status, kernel logs and disk activity. Allow XFS recovery and Longhorn rebuilds to finish. A quota check on a busy HDD can take minutes. Confirm the old writer is stopped before intervening in a pending pod deletion. Never force-promote a stale copy.

The Longhorn controller application enables automatic salvage cluster-wide. A salvaged replica can miss writes. Inspect database logs and compare application records before trusting a recovered copy. The three Tela database instances each use one local Longhorn replica on a distinct worker. A commit requires a synchronous standby. With only one database instance, writes can wait. Keep the control-plane host, networking and storage workers on a UPS with orderly shutdown.

For another PostgreSQL service, start from Clivetech/charts deploy/tela/tela-pg.yaml. Use a distinct cluster name, owner and database. Keep required node separation and synchronous replication. Use the generated application secret and writer service. Adapt the application startup query to its schema. Reserve longhorn-pg-local for replicated PostgreSQL. A single PVC in this class has no second copy. Add the new database to the backup and verification scripts before storing production data.

## Workstation jobs

The workstation must be awake with a stable LAN address and adequate free space. The jobs run under the local account via cron. The installed scripts and rclone live in ~/.local/lib/miladyos-recovery. The configuration directory ~/.config/miladyos-recovery holds restic.key, rclone.conf, s3.key, server.key and server.crt. Keep an encrypted offline copy of the configuration and an independent copy of the backup data. Losing the keys prevents recovery. Never commit them. Renew the TLS certificate before expiry and re-seal the Longhorn secret with the new trust certificate.

- At 00:13, 06:13, 12:13 and 18:13 workstation time, backup captures Talos etcd, Tela and its application secrets, Mattermost, Baserow, MLflow and ATE. Full sets retain seven days plus 30 daily snapshots. A partial set exits with an error and does not advance last-backup. Cutover archives are retained separately.
- Sunday at 04:20 verify checks restic and restores the latest complete Tela and Mattermost dumps to an isolated temporary Docker instance, queries the wiki and prunes unreferenced data.
- Cron starts the TLS S3 service with a singleton lock. Longhorn backs up default-group volumes at 20:30 UTC with one concurrent job and retains 14 backups per volume. Check individual Backup objects after each run. The workstation is also subject to power loss.
- Check ~/.local/state/miladyos-recovery for logs and UTC success timestamps. Cron skips runs while the workstation is off. Monitor free space on the home filesystem. Logical backups require 12 GiB free at start.

## Restore Tela to a separate target

```sh
export RESTIC_REPOSITORY="$HOME/.local/share/miladyos-recovery/restic"
export RESTIC_PASSWORD_FILE="$HOME/.config/miladyos-recovery/restic.key"
restic snapshots --host miladyos
umask 077
work=$(mktemp -d /dev/shm/restore.XXXXXXXX)
restic restore latest --tag scheduled --target "$work"
(cd "$work" && sha256sum -c SHA256SUMS)
```

Use a known good snapshot ID if the latest is suspect. The dedicated migration archive contains final.dump. Keep restored files private. The application secret includes encryption keys for existing records. Preserve these keys even when rotating database credentials.

Provision an empty PostgreSQL 17 database owned by tela with en_US.utf8 collation and pgvector installed by the administrator. On the isolated primary, prepare the table of contents and restore as the database owner.

```sh
pg_restore -l tela.dump | sed -E '/ EXTENSION | COMMENT /d' >toc
pg_restore -L toc --single-transaction --exit-on-error --no-owner --no-acl --role=tela -d tela tela.dump
```

Compare pages, spaces, users, files and sequences. Confirm replication before pointing the backend at the new secret. Keep writes paused while switching. After writes resume, the retired database is stale. Reconcile new records before any rollback. Remove temporary plaintext files after verification.

## Temporary worker quarantine

On 2026-12-15 we excluded x8604 (VM 104, talos-koo-1jr) after repeated disk read errors. Kubernetes stores the cordon on the Node. Longhorn stores the placement block on its own Node resource. Neither object belongs to an Argo CD application. Check both after a node replacement or re-registration.

```sh
ops/recovery/check-quarantine talos-koo-1jr
```

These controls leave existing pods and replicas in place. DaemonSets and explicitly bound pods may still run there. Before powering off the host, review the listed dependencies and verify healthy copies elsewhere. Only restore scheduling after the replacement disk and its storage path have passed checks. Confirm the node identity first.

```sh
kubectl uncordon talos-koo-1jr
kubectl -n longhorn-system patch nodes.longhorn.io talos-koo-1jr --type merge -p '{"spec":{"allowScheduling":true}}'
```

## Restore Clive chat

Each scheduled snapshot includes mattermost.dump. It contains users, channels, messages, server configuration and keys. Treat it as sensitive. Uploaded files and avatars are stored separately in the mattermost-files Longhorn claim. Its nightly backups can lag the database dump. Use recovery points close together and verify attachments after a restore.

Keep Mattermost scaled down through Git while restoring. Use an isolated, empty PostgreSQL 17 database owned by mattermost with pg_trgm and unaccent installed by the administrator. Follow the Tela archive extraction procedure above and substitute mattermost.dump, the mattermost database and role. Restore the file backup to a new longhorn-critical claim. Validate the restored database and files before switching the application. Keep the original copies until verification is complete.

The charts repository documents the startup checks. The weekly test restores the database and checks for an active admin, Clive team, Town Square and saved configuration. It does not restore the file volume. The two database restore tests share a 36 GiB tmpfs ceiling on the workstation. Review available RAM and test capacity as the databases grow.
