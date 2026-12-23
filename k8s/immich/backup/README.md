# Immich Backup

Automated monthly backups of the Immich library and PostgreSQL
database dumps using Kubernetes CronJobs, Restic and Cloudflare R2.

## Architecture

- Kubernetes CronJob for scheduling.
- Restic for encrypted and deduplicated backups.
- Cloudflare R2 for remote storage.
- Kubernetes Secret for credentials.
- ConfigMap for the backup script.
- ServiceAccount and RBAC for restricted Kubernetes API access.
- Read-only access to the Immich library PVC.

## Schedule

| Setting | Value |
|---|---|
| Schedule | `30 8 1 * *` |
| Timezone | Etc/UTC |
| Local time | 03:30 America/Lima |
| Frequency | First day of every month |
| Concurrency policy | Forbid |
| Missed execution window | 7 days |
| Maximum dump age | 48 hours |

## Requirements

- Kubernetes or k3s
- kubectl with Kustomize support
- Podman
- Existing Restic repository
- Cloudflare R2 credentials
- Immich automatic database backups enabled

## Kubernetes dependencies

| Resource | Name |
|---|---|
| Namespace | immich |
| Deployment | immich-server |
| PVC | immich-library-pvc |
| Pod selector | app=immich-server |

The backup container runs with UID and GID 1000.
Ensure that the library is readable by this identity.

## Installation

### 1. Build the container image

Run these commands on the k3s node that hosts the library.

```bash
podman build -t docker.io/library/immich-local-backup:v1 .
```

### 2. Import the image into k3s

```bash
set -o pipefail

podman save docker.io/library/immich-local-backup:v1 \
  | sudo k3s ctr images import -
```

Verify the image.

```bash
sudo k3s crictl images | grep immich-local-backup
```

The CronJob uses imagePullPolicy Never.
The image must be available on every eligible node.

### 3. Configure credentials

```bash
cp secret.example.yaml secret.yaml
chmod 600 secret.yaml
```

Encode each credential individually using Base64.

```bash
read -rs VALUE
printf '%s' "$VALUE" | base64 -w 0
echo
unset VALUE
```

Edit secret.yaml and populate all four fields.

| Variable | Description |
|---|---|
| AWS_ACCESS_KEY_ID | R2 access key |
| AWS_SECRET_ACCESS_KEY | R2 secret key |
| RESTIC_REPOSITORY | Restic S3 repository URL |
| RESTIC_PASSWORD | Original repository password |

Repository URL example:

```text
s3:https://ACCOUNT_ID.r2.cloudflarestorage.com/BUCKET_NAME
```

Preserve the original repository path, including any prefix.

Never commit secret.yaml.
Base64 encoding does not encrypt credentials.

Verify that Git ignores the file.

```bash
git check-ignore -v secret.yaml
```

Store the repository password independently from the server.

### 4. Deploy

Validate manifests.

```bash
kubectl apply --server-side \
  --field-manager=immich-backup \
  -k . --dry-run=server
```

Apply manifests.

```bash
kubectl apply --server-side \
  --field-manager=immich-backup \
  -k .
```

Verify deployment.

```bash
kubectl get cronjobs -n immich
```

## Execution modes

The MODE environment variable is defined in cronjob.yaml.

| Mode | Backup | Stop Immich | Prune |
|---|---|---|---|
| preflight | No | No | Dry run |
| trial | Yes | Yes | Dry run |
| monthly | Yes | Yes | Yes |

Use trial until a successful backup and restore have been verified.

## Backup workflow

1. Validate filesystem permissions.
2. Verify Immich availability.
3. Locate the latest PostgreSQL dump.
4. Validate dump age and gzip integrity.
5. Verify Restic repository connectivity.
6. Scale Immich Server to zero replicas.
7. Wait for Immich Server pods to terminate.
8. Create an encrypted Restic snapshot.
9. Run restic check.
10. Apply or simulate the retention policy.
11. Restore Immich Server to one replica.
12. Verify availability.

The database dump is generated independently by Immich.
It may predate the filesystem snapshot.

## Manual execution

Check that no other backup is running before creating a manual Job.
CronJob concurrency policies do not prevent independent manual Jobs.

### Preflight or trial

The following command requires jq.

```bash
MODE=preflight
JOB="immich-backup-${MODE}-$(date +%s)"

kubectl create job "$JOB" \
  --from=cronjob/immich-monthly-backup \
  -n immich --dry-run=client -o json |
  jq --arg mode "$MODE" '
    (.spec.template.spec.containers[0].env[]
      | select(.name=="MODE").value)=$mode
  ' |
  kubectl create -f -

kubectl logs -n immich -f "job/$JOB"
```

Set MODE=trial to create a real backup without pruning snapshots.

## Monitoring

```bash
kubectl get cronjobs -n immich
kubectl get jobs -n immich
kubectl get pods -n immich -l app=immich-monthly-backup
```

Inspect a specific execution.

```bash
kubectl logs -n immich job/JOB_NAME
kubectl describe job -n immich JOB_NAME
```

## Retention policy

The monthly mode keeps the latest snapshot matching the configured
host, path and tag.

- Host: server
- Path: /mnt/storage/immich
- Tags: immich, monthly
- Retention: one latest snapshot

```bash
restic forget \
  --tag immich \
  --host server \
  --path /mnt/storage/immich \
  --group-by host \
  --keep-last 1 \
  --prune
```

This operation permanently removes older matching snapshots.
Review the policy with --dry-run before enabling monthly mode.

## Restore procedure

Install Restic on a trusted recovery machine and configure the
repository credentials.

Required environment variables:

- AWS_ACCESS_KEY_ID
- AWS_SECRET_ACCESS_KEY
- AWS_DEFAULT_REGION=auto
- RESTIC_REPOSITORY
- RESTIC_PASSWORD_FILE or RESTIC_PASSWORD

List available snapshots.

```bash
restic snapshots --tag immich
```

Check repository consistency.

```bash
restic check
```

Restore a snapshot to an isolated directory with sufficient space.

```bash
RESTORE_DIR=$(mktemp -d)

restic restore SNAPSHOT_ID --target "$RESTORE_DIR"
```

Inspect recovered files.

```bash
ls -lah "$RESTORE_DIR/mnt/storage/immich"
ls -lah "$RESTORE_DIR/mnt/storage/immich/backups"
```

Verify recovered photos and test the database dump in an isolated,
compatible PostgreSQL environment before replacing production data.

Follow the Immich restore procedure for the installed version.

## Emergency recovery

If the backup process is interrupted by a node shutdown or SIGKILL,
Immich Server may remain scaled to zero replicas.

First confirm that no backup is running and that Immich was stopped
by the backup process.

```bash
kubectl get jobs,pods -n immich
```

Restore availability.

```bash
kubectl scale deployment immich-server \
  -n immich --replicas=1

kubectl rollout status deployment/immich-server \
  -n immich --timeout=180s
```

## Maintenance

After modifying backup.sh or Kubernetes manifests:

```bash
kubectl apply --server-side \
  --field-manager=immich-backup \
  -k .
```

Kustomize generates a new ConfigMap whenever backup.sh changes.

After modifying the Dockerfile, rebuild the image with a new version,
import it into k3s and update cronjob.yaml accordingly.

Periodically review unused ConfigMaps and verify that the local
container image remains available.
