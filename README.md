# Rancher backup ResourceSet helpers

Helpers for the [Rancher Backup-Restore Operator](https://github.com/rancher/backup-restore-operator) (`resources.cattle.io`). You need the operator installed and backup storage configured.

## Generate and apply a `ResourceSet`

```bash
./scripts/generate-resourceset-from-namespaces.sh -k /path/to/kubeconfig -m MY_RESOURCE_SET NS_ONE NS_TWO
kubectl apply -f ./MY_RESOURCE_SET.yaml
```

Use the same `MY_RESOURCE_SET` value as `resourceSetName` in the backup manifest when you use a generated set (see the note under **Backup**). If you omit `-m`, the script picks `generated-resourceset-<6-char hex>` so each run gets a distinct name and output file. Run `./scripts/generate-resourceset-from-namespaces.sh -h` for other flags.

## Backup

```bash
cat <<EOF | kubectl apply -f -
apiVersion: resources.cattle.io/v1
kind: Backup
metadata:
  name: common-resources-backups
spec:
  resourceSetName: common-resources-all
  retentionCount: 5
EOF
```

If you applied a generated `ResourceSet`, change `common-resources-all` to that object’s `metadata.name` (for example `MY_RESOURCE_SET`). Wait until the backup finishes and `status.filename` is set.

## Get the backup file name (manual)

```bash
kubectl get backup common-resources-backups -o jsonpath='{.status.filename}{"\n"}'
```

Use the printed value **exactly** as `backupFilename` in the next step (it may or may not end in `.tar.gz`, depending on storage and operator version).

## Restore

```bash
cat <<EOF | kubectl apply -f -
apiVersion: resources.cattle.io/v1
kind: Restore
metadata:
  name: common-resources-restore
spec:
  backupFilename: <BACKUP_FILENAME>.tar.gz
  prune: true
EOF
```

Replace `<BACKUP_FILENAME>.tar.gz` with the filename from the previous step. If `jsonpath` already returned a string that includes `.tar.gz`, paste that whole string and do not add another suffix.

## Optional: automated end-to-end test

`./scripts/test-backup-restore.sh -h` runs backup and then waits for you to clear the listed namespaces before proceeding to restore and confirms the resources. It blocks until namespaces are empty; use `./scripts/test-backup-restore.sh --generate-resourceset …` if you want it to create and apply the `ResourceSet` first. Default `Backup` / `Restore` object names include a timestamp and random suffix; with `--generate-resourceset`, the applied `ResourceSet` name is `<first-arg>-<random>` so repeated runs do not overwrite earlier CRs.


