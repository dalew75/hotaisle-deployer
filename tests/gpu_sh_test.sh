#!/usr/bin/env bash
# Tests for gpu.sh (and the --gpus path of deploy_and_run.sh) against a fake HotAisle API.
# Never touches the real state dir, ~/.hotaisle_last_vm or the real API: HOME, HOTAISLE_STATE_DIR and
# HOTAISLE_API all point at a temp dir / local fake server. Run: tests/gpu_sh_test.sh
# shellcheck disable=SC2016  # check() evals single-quoted conditions on purpose
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
FAKE_PID=''
cleanup() { [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

mkdir -p "$T/api" "$T/home" "$T/state/vms"
python3 -I "$ROOT/tests/fake_api.py" "$T/api" >"$T/port" &
FAKE_PID=$!
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
PORT=$(cat "$T/port")
export HOME="$T/home" HOTAISLE_STATE_DIR="$T/state" HOTAISLE_API="http://127.0.0.1:$PORT"
export HOTAISLE_SECRETS="$T/no-secrets.sh" HOTAISLE_TEAM_NAME=testteam HOTAISLE_TOKEN=testtoken DOWN_TIMEOUT=10
unset TS_AUTHKEY
GPU="$ROOT/gpu.sh"

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
check() { # <name> <command...>: passes when the command succeeds
    local n=$1; shift
    if "$@"; then ok "$n"; else bad "$n"; fi
}
reset_api() { rm -f "$T/api"/*; }

rec() { # <name> <json>
    echo "$2" | jq --arg n "$1" '. + {name: $n}' >"$T/state/vms/$1.json"
}

# ---- status: listed / gone / API error -------------------------------------------------------------------------------
reset_api
rec vm-new '{"backend":"vllm","created_at":1796133586,"ports":[8000],"host":"gpu-hotaisle","size":"mi300x-2x","model":"org/m","price_hourly":5.98}'
rec vm-old '{"backend":"vllm","created_at":1796133586,"ports":[8000,8001],"host":null}'
rec vm-gone '{"backend":"vllm","created_at":1796133586,"ports":[8000],"host":"gpu-hotaisle","size":"mi300x-1x","model":"x/y","price_hourly":2.99}'
echo '[{"name":"vm-new","status":"ready","gpus":[{"count":2}]},{"name":"vm-old","status":"creating","gpus":[{"count":4}]}]' >"$T/api/list.json"
out=$("$GPU" status); eq "status exits 0" "$?" 0
q() { jq -r --arg n "$1" ".[] | select(.id == \$n) | $2" <<<"$out"; }
eq "listed: status from HotAisle" "$(q vm-new .status)" ready
eq "listed: label" "$(q vm-new .label)" "2× MI300X"
eq "listed: size" "$(q vm-new .size)" mi300x-2x
eq "listed: region" "$(q vm-new .region)" hotaisle
eq "listed: price" "$(q vm-new .priceHourly)" 5.98
eq "listed: createdAt ISO" "$(q vm-new .createdAt)" "$(date -u -d @1796133586 +%Y-%m-%dT%H:%M:%SZ)"
eq "listed: endpoint" "$(q vm-new .endpoint)" "http://gpu-hotaisle:8000/v1"
eq "listed: model" "$(q vm-new .model)" org/m
eq "old record: size from API gpu count" "$(q vm-old .size)" mi300x-4x
eq "old record: price null" "$(q vm-old .priceHourly)" null
eq "old record: endpoint null (no host)" "$(q vm-old .endpoint)" null
eq "absent from list: gone" "$(q vm-gone .status)" gone
eq "one entry per record" "$(jq length <<<"$out")" 3
echo 500 >"$T/api/list.code"
out=$("$GPU" status); eq "API error: exits 0" "$?" 0
eq "API error: unknown" "$(q vm-new .status)" unknown
eq "API error: unknown even for the absent one" "$(q vm-gone .status)" unknown
rm -f "$T"/state/vms/*

# ---- up: argument validation -----------------------------------------------------------------------------------------
reset_api
"$GPU" up mi300x-3x hotaisle org/m >/dev/null 2>&1; eq "up bad size -> 2" "$?" 2
"$GPU" up gpu-h100x1 hotaisle org/m >/dev/null 2>&1; eq "up wrong family -> 2" "$?" 2
"$GPU" up mi300x-2x hotaisle >/dev/null 2>&1; eq "up missing model -> 2" "$?" 2
"$GPU" up mi300x-2x hotaisle org/m >/dev/null 2>&1; eq "up without TS_AUTHKEY -> 3" "$?" 3
check "no TS_AUTHKEY: nothing was requested" eval '[ ! -e "$T/api/requests.log" ]'

# stubbed deploy: check the command line and environment it gets
cat >"$T/stub.sh" <<'STUB'
#!/usr/bin/env bash
{ printf '%s\n' "$@"; echo "TS_HOSTNAME=$TS_HOSTNAME NO_LOG_TERMINAL=$NO_LOG_TERMINAL STDIN_TTY=$([ -t 0 ] && echo y || echo n)"; } >"$STUB_OUT"
exit "${STUB_EXIT:-0}"
STUB
chmod +x "$T/stub.sh"
export HOTAISLE_DEPLOY_CMD="$T/stub.sh" STUB_OUT="$T/stub.out" TS_AUTHKEY=tskey-test
"$GPU" up mi300x-2x hotaisle org/m -- --max-model-len 8192 --foo >/dev/null 2>&1; eq "up with stub -> 0" "$?" 0
eq "up passes the deploy args" "$(head -n -1 "$T/stub.out" | tr '\n' ' ')" "--backend vllm --model org/m --gpus 2 --vllm-tp 2 --vllm-extra-args --max-model-len 8192 --foo "
eq "up env" "$(tail -n 1 "$T/stub.out")" "TS_HOSTNAME=gpu-hotaisle NO_LOG_TERMINAL=1 STDIN_TTY=n"
STUB_EXIT=4 "$GPU" up mi300x-1x hotaisle org/m >/dev/null 2>&1; eq "deploy exit 4 passes through" "$?" 4
unset HOTAISLE_DEPLOY_CMD

# ---- up with the real deploy_and_run.sh: size not free -> 4, nothing created -----------------------------------------
echo null >"$T/api/available.json"
"$GPU" up mi300x-2x hotaisle org/m >/dev/null 2>&1; eq "nothing available -> 4" "$?" 4
echo '[{"cpu_cores":26,"cpus":{"count":1,"manufacturer":"Intel","model":"X","cores":26,"frequency":1},"disk_capacity":5,"ram_capacity":6,"gpus":[{"count":1,"manufacturer":"AMD","model":"MI300X"}]}]' >"$T/api/available.json"
"$GPU" up mi300x-2x hotaisle org/m >/dev/null 2>&1; eq "only 1x free, asked 2x -> 4" "$?" 4
check "no POST when the size isn't free" eval '! grep -q ^POST "$T/api/requests.log"'
# a matching entry: the POST body comes from it (the fake answers {} = no VM name -> exit 1, nothing created)
echo '[{"cpu_cores":26,"cpus":{"count":1,"manufacturer":"Intel","model":"X","cores":26,"frequency":1},"disk_capacity":5,"ram_capacity":6,"gpus":[{"count":2,"manufacturer":"AMD","model":"MI300X"}]},
       {"cpu_cores":13,"cpus":{"count":1},"disk_capacity":1,"ram_capacity":2,"gpus":[{"count":1}]}]' >"$T/api/available.json"
"$GPU" up mi300x-2x hotaisle org/m >/dev/null 2>&1; eq "matching entry, fake creates no VM -> 1" "$?" 1
eq "POST body: gpus count 2" "$(jq -r '.gpus[0].count' "$T/api/posts.log")" 2
eq "POST body: cpu_cores from the 2x entry" "$(jq -r '.cpu_cores' "$T/api/posts.log")" 26
eq "POST body: same keys as before" "$(jq -r 'keys | join(",")' "$T/api/posts.log")" "cpu_cores,cpus,disk_capacity,gpus,ram_capacity,user_data_url"
check "no last-VM file written" eval '[ ! -e "$HOME/.hotaisle_last_vm" ]'
unset TS_AUTHKEY

# ---- down -------------------------------------------------------------------------------------------------------------
reset_api
"$GPU" down nope >/dev/null 2>&1; eq "down without record -> 2" "$?" 2
"$GPU" down 'bad name' >/dev/null 2>&1; eq "down bad name -> 2" "$?" 2
rec vm-a '{"backend":"vllm","created_at":1796133586,"ports":[8000],"host":"gpu-hotaisle"}'
echo '[{"name":"vm-a","status":"ready","gpus":[{"count":1}]},{"name":"other","status":"ready"}]' >"$T/api/list.json"
"$GPU" down vm-a >/dev/null 2>&1; eq "down -> 0" "$?" 0
check "down removed the record" eval '[ ! -e "$T/state/vms/vm-a.json" ]'
check "down sent DELETE for vm-a" eval 'grep -q "DELETE .*virtual_machines/vm-a/" "$T/api/requests.log"'
check "other VM untouched" eval '! grep -q "DELETE .*other" "$T/api/requests.log"'
rec vm-b '{"backend":"vllm","created_at":1796133586,"ports":[8000],"host":null}'
"$GPU" down vm-b >/dev/null 2>&1; eq "down of a VM already gone -> 0" "$?" 0
check "already gone: no second DELETE" eval '[ "$(grep -c DELETE "$T/api/requests.log")" = 1 ]'

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
