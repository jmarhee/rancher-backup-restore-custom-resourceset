#!/usr/bin/env bash
# End-to-end test: create a resources.cattle.io Backup, print the backup filename,
# block until target namespaces are effectively empty (after you uninstall workloads),
# apply a Restore using that filename, wait for restore completion, then verify
# workloads exist again.
#
# Prerequisites: kubectl configured; Rancher Backup-Restore Operator installed;
# default backup storage configured. A ResourceSet CR named resourceSetName must
# exist unless you pass --generate-resourceset (then this script creates it first).
#
# Usage:
#   ./test-backup-restore.sh [options] <resourceSetName> <namespace> [<namespace> ...]
#
#   <resourceSetName> is the ResourceSet metadata.name and Backup.spec.resourceSetName
#   (not a Kubernetes namespace). With --generate-resourceset it is treated as a base
#   name: the applied ResourceSet becomes <resourceSetName>-<random> to avoid collisions.
#
# Options:
#   -k FILE       kubeconfig path
#   -c NAME       kubectl context
#   --generate-resourceset   Run generate-resourceset-from-namespaces.sh for the same
#                 namespaces, then kubectl apply. ResourceSet name becomes <first-arg>-<random>.
#   -b NAME       Backup metadata.name (default: br-test-<unix_ts>-<random>)
#   -r NAME       Restore metadata.name (default: br-restore-<unix_ts>-<random>)
#   -p SECONDS    poll interval for waits (default: 15)
#   --backup-timeout SEC     max wait for backup filename (default: 3600)
#   --restore-timeout SEC    max wait for restore completion (default: 3600)
#   -h            help
#
# Example (recommended — creates ResourceSet then backup/restore):
#   ./test-backup-restore.sh -k ../context-resources/kubeconfig --generate-resourceset \
#     my-team-backup app-ns-one app-ns-two
#   # With --generate-resourceset, the applied ResourceSet name is my-team-backup-<random>
#
# Example (ResourceSet already applied manually):
#   ./test-backup-restore.sh -k ../context-resources/kubeconfig \
#     my-team-backup app-ns-one app-ns-two

set -euo pipefail

unique_suffix() {
	if command -v openssl >/dev/null 2>&1; then
		openssl rand -hex 3
	else
		printf '%03x%03x' "$RANDOM" "$RANDOM"
	fi
}

kubeconfig=""
context=""
backup_name=""
restore_name=""
poll_interval="15"
backup_timeout="3600"
restore_timeout="3600"
generate_resourceset=false

usage() {
	sed -n '2,/^$/s/^# \{0,1\}//p' "$0" | head -n 55
}

while [[ $# -gt 0 ]]; do
	case "$1" in
	-k)
		kubeconfig=$2
		shift 2
		;;
	-c)
		context=$2
		shift 2
		;;
	-b)
		backup_name=$2
		shift 2
		;;
	-r)
		restore_name=$2
		shift 2
		;;
	-p)
		poll_interval=$2
		shift 2
		;;
	--backup-timeout)
		backup_timeout=$2
		shift 2
		;;
	--restore-timeout)
		restore_timeout=$2
		shift 2
		;;
	--generate-resourceset)
		generate_resourceset=true
		shift
		;;
	-h)
		usage
		exit 0
		;;
	-*)
		echo "unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	*)
		break
		;;
	esac
done

if [[ $# -lt 2 ]]; then
	echo "error: need <resourceSetName> and at least one namespace" >&2
	usage >&2
	exit 2
fi

resource_set_name=$1
shift
namespaces=("$@")

_run_id=$(unique_suffix)
if [[ $generate_resourceset == true ]]; then
	resource_set_name="${resource_set_name}-${_run_id}"
fi

ts=$(date +%s)
if [[ -z $backup_name ]]; then
	backup_name="br-test-${ts}-${_run_id}"
fi
if [[ -z $restore_name ]]; then
	restore_name="br-restore-${ts}-${_run_id}"
fi

if ! command -v kubectl >/dev/null 2>&1; then
	echo "error: kubectl not found" >&2
	exit 1
fi

kubectl_args=()
if [[ -n $kubeconfig ]]; then
	kubectl_args+=(--kubeconfig "$kubeconfig")
fi
if [[ -n $context ]]; then
	kubectl_args+=(--context "$context")
fi

kubectl_cmd() {
	command kubectl "${kubectl_args[@]}" "$@"
}

apply_generated_resourceset() {
	local gen_script rs_tmp gen_args
	gen_script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/generate-resourceset-from-namespaces.sh"
	if [[ ! -f $gen_script ]]; then
		log "error: ResourceSet generator not found: ${gen_script}"
		exit 1
	fi
	rs_tmp=$(mktemp "${TMPDIR:-/tmp}/resourceset.XXXXXX")
	gen_args=(-m "$resource_set_name" -o "$rs_tmp")
	[[ -n $kubeconfig ]] && gen_args+=(-k "$kubeconfig")
	[[ -n $context ]] && gen_args+=(-c "$context")
	log "generating ResourceSet '${resource_set_name}' for namespaces: ${namespaces[*]}"
	bash "$gen_script" "${gen_args[@]}" "${namespaces[@]}"
	log "applying ResourceSet from ${rs_tmp}"
	kubectl_cmd apply -f "$rs_tmp"
	rm -f "$rs_tmp"
	if ! kubectl_cmd get "resourcesets.resources.cattle.io/${resource_set_name}" -o name &>/dev/null; then
		log "error: ResourceSet ${resource_set_name} not found after apply"
		exit 1
	fi
	log "ResourceSet ${resource_set_name} is present"
}

log() {
	printf '[%s] %s\n' "$(date -Iseconds 2>/dev/null || date)" "$*" >&2
}

wait_deadline() {
	local label=$1
	local timeout=$2
	shift 2
	local start now
	start=$(date +%s)
	while true; do
		if "$@"; then
			return 0
		fi
		now=$(date +%s)
		if ((now - start > timeout)); then
			log "timeout (${timeout}s) waiting: ${label}"
			return 1
		fi
		sleep "$poll_interval"
	done
}

# Backup is ready when status.filename is set (operator fills this when the archive exists).
backup_has_filename() {
	local fn
	fn=$(kubectl_cmd get backup "$backup_name" -o jsonpath='{.status.filename}' 2>/dev/null || true)
	[[ -n $fn ]]
}

# True if any target namespace still has pods or common workload controllers.
namespaces_still_occupied() {
	local ns c
	for ns in "${namespaces[@]}"; do
		if ! kubectl_cmd get namespace "$ns" -o name &>/dev/null; then
			continue
		fi
		c=$(kubectl_cmd get pods -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
		if [[ ${c:-0} -gt 0 ]]; then
			return 0
		fi
		for gvk in deployments.apps statefulsets.apps daemonsets.apps jobs.batch cronjobs.batch; do
			c=$(kubectl_cmd get "$gvk" -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
			if [[ ${c:-0} -gt 0 ]]; then
				return 0
			fi
		done
	done
	return 1
}

restore_is_complete() {
	local ts_ready
	ts_ready=$(kubectl_cmd get restore "$restore_name" -o jsonpath='{.status.restoreCompletionTs}' 2>/dev/null || true)
	[[ -n $ts_ready ]] && return 0
	local st
	st=$(kubectl_cmd get restore "$restore_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
	[[ $st == "True" ]] && return 0
	return 1
}

workloads_present_again() {
	local ns p d
	for ns in "${namespaces[@]}"; do
		if ! kubectl_cmd get namespace "$ns" -o name &>/dev/null; then
			log "namespace missing after restore: ${ns}"
			return 1
		fi
		p=$(kubectl_cmd get pods -n "$ns" -o name 2>/dev/null | wc -l | tr -d '[:space:]')
		d=$(kubectl_cmd get deployments.apps -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')
		if [[ ${p:-0} -eq 0 && ${d:-0} -eq 0 ]]; then
			log "no pods or deployments yet in ${ns}"
			return 1
		fi
	done
	return 0
}

if [[ $generate_resourceset == true ]]; then
	apply_generated_resourceset
fi

log "creating Backup '${backup_name}' (resourceSetName=${resource_set_name})"
kubectl_cmd apply -f - <<EOF
apiVersion: resources.cattle.io/v1
kind: Backup
metadata:
  name: ${backup_name}
spec:
  resourceSetName: ${resource_set_name}
  retentionCount: 5
EOF

log "waiting for backup archive (status.filename) — timeout ${backup_timeout}s"
if ! wait_deadline "backup filename" "$backup_timeout" backup_has_filename; then
	exit 1
fi

backup_filename=$(kubectl_cmd get backup "$backup_name" -o jsonpath='{.status.filename}')
if [[ -z $backup_filename ]]; then
	log "error: empty status.filename on backup ${backup_name}" >&2
	exit 1
fi

# Only line printed to stdout (for scripts): the archive name used by Restore.
printf '%s\n' "$backup_filename"
log "reported backup filename (stdout): ${backup_filename}"

log "waiting until namespaces are empty (uninstall workloads in: ${namespaces[*]}) — no timeout"
while namespaces_still_occupied; do
	log "namespaces still have pods or workloads; sleeping ${poll_interval}s"
	sleep "$poll_interval"
done
log "all listed namespaces are empty (or missing); proceeding to restore"

log "creating Restore '${restore_name}' from backupFilename=${backup_filename}"
kubectl_cmd apply -f - <<EOF
apiVersion: resources.cattle.io/v1
kind: Restore
metadata:
  name: ${restore_name}
spec:
  backupFilename: ${backup_filename}
  prune: true
EOF

log "waiting for restore completion — timeout ${restore_timeout}s"
if ! wait_deadline "restore complete" "$restore_timeout" restore_is_complete; then
	log "restore did not report completion in time; check: kubectl get restore ${restore_name} -o yaml" >&2
	exit 1
fi

log "waiting for workloads to reappear in: ${namespaces[*]}"
if ! wait_deadline "workloads after restore" "$restore_timeout" workloads_present_again; then
	log "workloads not detected in time after restore" >&2
	exit 1
fi

log "confirmation — namespaces and workload counts:"
for ns in "${namespaces[@]}"; do
	printf '  %s: ' "$ns" >&2
	kubectl_cmd get pods -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]' >&2
	printf ' pods, ' >&2
	kubectl_cmd get deployments.apps -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]' >&2
	printf ' deployments\n' >&2
done

log "confirmation: workloads are present again in all listed namespaces."
log "done. Backup CR: ${backup_name}  Restore CR: ${restore_name}"
