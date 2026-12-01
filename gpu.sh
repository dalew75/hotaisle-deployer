#!/usr/bin/env bash
###############################################################################
# gpu.sh — lifecycle contract for GPU VMs this repo created (used by ../ai-gateway's gpu-meter)
#
#   gpu.sh record <vm> [endpoint] [model]   refresh a record's endpoint / model (deploy_and_run.sh writes the rest)
#   gpu.sh status                           JSON array: one entry per recorded VM, with live status
#   gpu.sh down <vm>                        delete it, wait until HotAisle no longer lists it, drop the record
#   gpu.sh up <size> <region> <hf-model> [-- vllm args]   create + serve in tailnet mode, unattended
#
# <size> is mi300x-<1|2|4|8>x; <region> is ignored (HotAisle has one). Records: $HOTAISLE_STATE_DIR (default
# ~/.local/state/hotaisle-deployer)/vms/<vm>.json. Only VMs with a record are ever deleted by `down`.
# Credentials (HOTAISLE_TEAM_NAME, HOTAISLE_TOKEN, TS_AUTHKEY): the environment, else $HOTAISLE_SECRETS
# (default ~/.config/hotaisle/secrets.sh). `up` bills from the moment the VM exists; the caller asks the owner first.
# Test hooks: HOTAISLE_API (fake server), HOTAISLE_DEPLOY_CMD (stub for deploy_and_run.sh), DOWN_TIMEOUT.
# Exit codes: 0 ok, 1 API/other error, 2 bad arguments or no record, 3 no tailnet key, 4 that size isn't free.
###############################################################################
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${HOTAISLE_STATE_DIR:-$HOME/.local/state/hotaisle-deployer}"
VM_DIR="$STATE_DIR/vms"
API="${HOTAISLE_API:-https://admin.hotaisle.app/api}"
SECRETS="${HOTAISLE_SECRETS:-$HOME/.config/hotaisle/secrets.sh}"
DOWN_TIMEOUT="${DOWN_TIMEOUT:-200}"
DEPLOY_CMD="${HOTAISLE_DEPLOY_CMD:-$HERE/deploy_and_run.sh}"

usage() { sed -n '4,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

load_secrets() { # fills only what the environment lacks
    if [ -f "$SECRETS" ]; then
        local k
        for k in HOTAISLE_TEAM_NAME HOTAISLE_TOKEN TS_AUTHKEY; do
            if [ -z "${!k:-}" ]; then
                # shellcheck source=/dev/null
                v=$(set +u; . "$SECRETS" >/dev/null 2>&1; echo "${!k:-}")
                [ -n "$v" ] && export "$k=$v"
            fi
        done
    fi
    return 0
}
need_api_creds() {
    load_secrets
    if [ -z "${HOTAISLE_TEAM_NAME:-}" ] || [ -z "${HOTAISLE_TOKEN:-}" ]; then echo "Error: HOTAISLE_TEAM_NAME / HOTAISLE_TOKEN not set (see $SECRETS)." >&2; exit 2; fi
    export HOTAISLE_TEAM_NAME HOTAISLE_TOKEN
}

BODY='' CODE=''
list_vms() { # GET the team's VM list → sets BODY and CODE
    local out
    out=$(curl -s -m 30 -w '\n%{http_code}' -H 'accept: application/json' -H "Authorization: Token $HOTAISLE_TOKEN" \
        "$API/teams/$HOTAISLE_TEAM_NAME/virtual_machines/") || true
    CODE=${out##*$'\n'}
    BODY=${out%$'\n'*}
    if [ "$CODE" = 200 ] && ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$BODY"; then CODE=bad; fi
    return 0
}

valid_vm() { [[ ${1:-} =~ ^[A-Za-z0-9._-]+$ ]]; }

record() { # <vm> [endpoint] [model]
    local vm=${1:-} endpoint=${2:-} model=${3:-} file
    valid_vm "$vm" || { echo "Error: not a VM name: $vm" >&2; exit 2; }
    file="$VM_DIR/$vm.json"
    [ -f "$file" ] || { echo "Error: no record for VM $vm (deploy_and_run.sh writes it)." >&2; exit 2; }
    jq --arg endpoint "$endpoint" --arg model "$model" '
      (if $endpoint != "" then .endpoint = $endpoint else . end) | (if $model != "" then .model = $model else . end)' "$file" > "$file.tmp"
    mv "$file.tmp" "$file"
    echo "Recorded VM $vm in $file"
}

status() {
    local f listed='[]' out='[]'
    need_api_creds
    list_vms
    [ "$CODE" = 200 ] && listed=$BODY
    shopt -s nullglob
    for f in "$VM_DIR"/*.json; do
        out=$(jq -c --slurpfile r "$f" --argjson l "$listed" --arg code "$CODE" '
          $r[0] as $x | ([$l[] | select(.name == $x.name)][0]) as $v |
          ($x.size // (if $v then ([$v.gpus[]?.count] | add | if . then "mi300x-\(.)x" else null end) else null end)) as $size |
          (($size // "") | (capture("^mi300x-(?<n>[0-9]+)x$")? // {}) | .n) as $n |
          . + [{provider: "hotaisle", id: $x.name, name: $x.name,
                label: (if $n == null then "MI300X" elif $n == "1" then "MI300X" else $n + "× MI300X" end),
                size: $size, region: "hotaisle", priceHourly: ($x.price_hourly | if type == "number" then . else null end),
                createdAt: (try ($x.created_at | todate) catch null),
                endpoint: (if $x.host then "http://\($x.host):\($x.ports[0] // 8000)/v1" else null end),
                model: ($x.model // null),
                status: (if $code != "200" then "unknown" elif $v then ($v.status // "unknown") else "gone" end)}]' <<<"$out")
    done
    jq . <<<"$out"
}

down() { # <vm>
    local vm=${1:-} deadline
    valid_vm "$vm" || { echo "Error: not a VM name: $vm" >&2; exit 2; }
    [ -f "$VM_DIR/$vm.json" ] || { echo "Error: no record for VM $vm; gpu.sh only deletes VMs it recorded." >&2; exit 2; }
    need_api_creds
    list_vms
    if [ "$CODE" = 200 ] && ! jq -e --arg n "$vm" 'any(.[]; .name == $n)' >/dev/null <<<"$BODY"; then
        rm -f "$VM_DIR/$vm.json"
        echo "VM $vm is already gone; record removed."
        return 0
    fi
    "$HERE/destroy_vm.sh" "$vm" >&2 || { echo "Error: delete of VM $vm failed." >&2; exit 1; }
    deadline=$((SECONDS + DOWN_TIMEOUT))
    while :; do
        list_vms
        if [ "$CODE" = 200 ] && ! jq -e --arg n "$vm" 'any(.[]; .name == $n)' >/dev/null <<<"$BODY"; then break; fi
        [ "$SECONDS" -ge "$deadline" ] && { echo "Error: VM $vm still listed after ${DOWN_TIMEOUT}s; check the HotAisle console." >&2; exit 1; }
        sleep 5
    done
    rm -f "$VM_DIR/$vm.json"
    echo "VM $vm deleted."
}

up() { # <size> <region> <model> [-- vllm args]
    local size=${1:-} model=${3:-} n
    [ $# -ge 3 ] || usage
    shift 3
    [[ $size =~ ^mi300x-(1|2|4|8)x$ && -n $model ]] || { echo "Error: up mi300x-<1|2|4|8>x <region> <hf-model> [-- vllm args]" >&2; exit 2; }
    n=${size#mi300x-}; n=${n%x}
    [ "${1:-}" = -- ] && shift
    load_secrets
    [ -n "${TS_AUTHKEY:-}" ] || { echo "Error: no tailnet key: set TS_AUTHKEY (env or $SECRETS). Nothing was created." >&2; exit 3; }
    need_api_creds
    export TS_AUTHKEY NO_LOG_TERMINAL=1 TS_HOSTNAME=gpu-hotaisle
    local args=(--backend vllm --model "$model" --gpus "$n" --vllm-tp "$n")
    [ $# -gt 0 ] && args+=(--vllm-extra-args "$*")
    # deploy_and_run.sh uses paths relative to the repo; exits 4 when that size isn't free (nothing created)
    cd "$HERE"
    exec "$DEPLOY_CMD" "${args[@]}" </dev/null
}

case "${1:-}" in
    record) [ $# -ge 2 ] || usage; record "$2" "${3:-}" "${4:-}" ;;
    status) status ;;
    down)   [ $# -eq 2 ] || usage; down "$2" ;;
    up)     [ $# -ge 4 ] || usage; shift; up "$@" ;;
    *)      usage ;;
esac
