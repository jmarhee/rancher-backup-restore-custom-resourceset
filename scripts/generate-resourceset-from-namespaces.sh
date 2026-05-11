#!/usr/bin/env bash
# Generate a Rancher Backup-Restore Operator ResourceSet manifest (resourceSelectors)
# by probing the cluster for namespaced resource types that actually contain objects
# in one or more namespaces. Includes core APIs and CRDs discoverable via
# `kubectl api-resources`.
#
# Also emits a selector for the cluster-scoped Namespace object (v1/Namespace) with
# resourceNames set to each requested namespace that exists, so restore can recreate
# the namespace before namespaced resources apply.
#
# Usage:
#   ./generate-resourceset-from-namespaces.sh [options] <namespace> [<namespace> ...]
#
# Options:
#   -o FILE       Write YAML to FILE (default: ./<metadata name>.yaml in cwd; see -m)
#   -k FILE       Path to kubeconfig (default: $KUBECONFIG or ~/.kube/config)
#   -c NAME       kubectl context name
#   -m NAME       ResourceSet metadata.name (default: generated-resourceset-<random>)
#   -t SECONDS    Per-request timeout for kubectl get (default: 15)
#   -j N          Max concurrent resource probes (default: 8)
#   -h            Show this help
#
# Example:
#   ./generate-resourceset-from-namespaces.sh -k ../context-resources/kubeconfig \
#     -m my-apps-backup cattle-system my-app-ns
#   # writes ./my-apps-backup.yaml ; use -o to pick another path

set -euo pipefail

unique_suffix() {
	if command -v openssl >/dev/null 2>&1; then
		openssl rand -hex 3
	else
		printf '%03x%03x' "$RANDOM" "$RANDOM"
	fi
}

outfile=""
kubeconfig=""
context=""
metadata_name=""
request_timeout="15"
parallel_jobs="8"

usage() {
	sed -n '2,/^$/s/^# \{0,1\}//p' "$0" | head -n 35
}

while getopts ':o:k:c:m:t:j:h' opt; do
	case "$opt" in
	o) outfile=$OPTARG ;;
	k) kubeconfig=$OPTARG ;;
	c) context=$OPTARG ;;
	m) metadata_name=$OPTARG ;;
	t) request_timeout=$OPTARG ;;
	j) parallel_jobs=$OPTARG ;;
	h)
		usage
		exit 0
		;;
	\?)
		echo "unknown option: -$OPTARG" >&2
		usage >&2
		exit 2
		;;
	esac
done
shift $((OPTIND - 1))

if [[ -z $metadata_name ]]; then
	metadata_name="generated-resourceset-$(unique_suffix)"
fi

if [[ -z $outfile ]]; then
	outfile="./${metadata_name}.yaml"
fi

if [[ $# -lt 1 ]]; then
	echo "error: at least one namespace is required" >&2
	usage >&2
	exit 2
fi

if ! [[ "$parallel_jobs" =~ ^[1-9][0-9]*$ ]]; then
	echo "error: -j must be a positive integer" >&2
	exit 2
fi

if ! command -v kubectl >/dev/null 2>&1; then
	echo "error: kubectl is not installed or not on PATH" >&2
	exit 1
fi

namespaces=("$@")
valid_namespaces=()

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

# Returns 0 if at least one object exists in namespace for this resource plural.
resource_has_instances() {
	local plural=$1
	local ns=$2
	local name
	if ! name=$(kubectl_cmd get "$plural" -n "$ns" \
		--request-timeout="${request_timeout}s" \
		-o jsonpath='{.items[0].metadata.name}' 2>/dev/null); then
		return 1
	fi
	[[ -n $name ]]
}

# Emit sorted unique "apiVersion|Kind" lines for resources with instances in any namespace.
collect_hits() {
	local list_file merge_dir plural apiversion kind idx running
	list_file=$(mktemp)
	merge_dir=$(mktemp -d)
	kubectl_cmd api-resources --verbs=list --namespaced=true 2>/dev/null | tail -n +2 |
		awk 'NF >= 4 {
			nf = NF
			printf "%s|%s|%s\n", $1, $(nf-2), $nf
		}' >"$list_file"

	idx=0
	while IFS='|' read -r plural apiversion kind; do
		[[ -z $plural || -z $apiversion || -z $kind ]] && continue
		while :; do
			running=$(jobs -r 2>/dev/null | wc -l | tr -d '[:space:]')
			if ((running < parallel_jobs)); then
				break
			fi
			sleep 0.05
		done
		idx=$((idx + 1))
		(
			local ns
			for ns in "${namespaces[@]}"; do
				if resource_has_instances "$plural" "$ns"; then
					printf '%s|%s\n' "$apiversion" "$kind" >"$merge_dir/hit.${idx}"
					exit 0
				fi
			done
		) &
	done <"$list_file"
	wait
	shopt -s nullglob
	local files=("$merge_dir"/hit.*)
	if (( ${#files[@]} > 0 )); then
		sort -u "${files[@]}"
	fi
	shopt -u nullglob
	rm -rf "$merge_dir" "$list_file"
}

# Cluster-scoped Namespace objects for namespaces that exist (ResourceSet uses resourceNames).
emit_namespace_resource_selector() {
	(( ${#valid_namespaces[@]} == 0 )) && return
	printf '  - apiVersion: v1\n'
	printf '    kinds:\n'
	printf '      - Namespace\n'
	printf '    resourceNames:\n'
	local ns
	while IFS= read -r ns; do
		[[ -z $ns ]] && continue
		printf '      - %s\n' "$ns"
	done < <(printf '%s\n' "${valid_namespaces[@]}" | sort)
}

emit_selectors() {
	local current_av="" kinds=()
	flush_block() {
		local av=$1
		shift
		local -a ks=("$@")
		[[ ${#ks[@]} -eq 0 ]] && return
		printf '  - apiVersion: %s\n' "$av"
		printf '    kinds:\n'
		local k
		for k in "${ks[@]}"; do printf '      - %s\n' "$k"; done
		printf '    namespaces:\n'
		local ns
		for ns in "${namespaces[@]}"; do printf '      - %s\n' "$ns"; done
	}
	while IFS='|' read -r av kind; do
		[[ -z $av || -z $kind ]] && continue
		if [[ -n $current_av && $av != "$current_av" ]]; then
			flush_block "$current_av" "${kinds[@]}"
			kinds=()
		fi
		current_av=$av
		kinds+=("$kind")
	done
	[[ ${#kinds[@]} -gt 0 ]] && flush_block "$current_av" "${kinds[@]}"
}

emit_document() {
	local hits
	hits=$(collect_hits)
	if [[ -z $hits ]]; then
		echo "warning: no namespaced resources with objects were found in the given namespaces" >&2
	fi
	printf '%s\n' 'apiVersion: resources.cattle.io/v1'
	printf '%s\n' 'kind: ResourceSet'
	printf '%s\n' 'metadata:'
	printf '%s\n' "  name: ${metadata_name}"
	printf '%s\n' 'resourceSelectors:'
	emit_namespace_resource_selector
	printf '%s\n' "$hits" | sort -t'|' -k1,1 -k2,2 | emit_selectors
}

for ns in "${namespaces[@]}"; do
	if kubectl_cmd get namespace "$ns" -o name --request-timeout="${request_timeout}s" &>/dev/null; then
		valid_namespaces+=("$ns")
	else
		echo "warning: namespace '${ns}' was not found or is not readable; probes may return nothing for it" >&2
	fi
done

emit_document >"$outfile"
echo "wrote ResourceSet to ${outfile}" >&2
