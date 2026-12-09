#!/usr/bin/env bash
# Offline tests for the deployment actions (Create-Deployment, Get-Deployment,
# Set-Deployment-Status, Set-Prod-Version). Each action's real shell command is
# read from its action.yml and run against a fake `gh` that records its
# arguments, so no token and no network are needed.
#
# What they pin: inputs reach the shell through the step's `env:`, never pasted
# into its source, so a value holding "$", quotes, a backtick or "&" arrives at
# the GitHub API exactly as written.
# Run: bash .github/actions/deployment-actions.test.sh   (needs bash, jq, python3 + PyYAML)
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

# A value no shell may touch: expansion, command substitution, both quote kinds,
# a backtick and a query separator.
HOSTILE='rel-$BUILD_NUMBER "q" '"'"'s'"'"' `id` a&b=c'
export BUILD_NUMBER=123   # set, so an expansion would visibly change the value

# Fake gh: writes each argument on its own NUL-terminated record per call, then
# answers like the API for the endpoints these actions use.
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
n=$(( $(ls "$GH_LOG" 2>/dev/null | wc -l) + 1 ))
printf '%s\0' "$@" >"$GH_LOG/$n"
case "$2" in
  */statuses) echo '[{"state":"success"}]' ;;
  *) echo '{"id":42,"url":"https://api/x/42","statuses_url":"repos/o/r/deployments/42/statuses","ref":"main"}' ;;
esac
EOF
chmod +x "$work/bin/gh"

# Print the retry step's command and its env for ACTION, with the inputs given as
# NAME=VALUE arguments substituted the way GitHub evaluates `${{ inputs.NAME }}`
# in `env:`. Fails if any `${{` is left in the command itself.
cat >"$work/extract.py" <<'EOF'
import json, re, sys, yaml
path, out_cmd, out_env = sys.argv[1:4]
inputs = dict(a.split('=', 1) for a in sys.argv[4:])
doc = yaml.safe_load(open(path))
step = next(s for s in doc['runs']['steps'] if str(s.get('uses', '')).startswith('nick-fields/retry'))
cmd = step['with']['command']
if '${{' in cmd:
    sys.exit('command still interpolates: ' + re.search(r'\$\{\{[^}]*\}\}', cmd).group(0))
def ev(v):
    m = re.fullmatch(r'\$\{\{\s*(inputs\.(\w+)|github\.ref)\s*\}\}', str(v))
    if not m: sys.exit('unexpected env value ' + str(v))
    if m.group(1) == 'github.ref': return inputs.get('github.ref', 'refs/heads/main')
    name = m.group(2)
    return inputs.get(name, str(doc['inputs'].get(name, {}).get('default', '')))
open(out_cmd, 'w').write(cmd)
json.dump({k: ev(v) for k, v in step.get('env', {}).items()}, open(out_env, 'w'))
EOF

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [[ -n "${2:-}" ]] && sed 's/^/     | /' <<<"$2"; }

# run_action ACTION NAME=VALUE...  -> runs it; sets $out, $rc; calls in $GH_LOG
run_action() {
  local action="$1"; shift
  export GH_LOG="$work/log"; rm -rf "$GH_LOG"; mkdir -p "$GH_LOG"
  : >"$work/github_output"
  if ! python3 "$work/extract.py" "$here/$action/action.yml" "$work/cmd" "$work/env.json" "$@" 2>"$work/err"; then
    out=$(cat "$work/err"); rc=99; return
  fi
  local -a envs=()
  while IFS= read -r -d '' kv; do envs+=("$kv"); done < <(jq -j 'to_entries[] | "\(.key)=\(.value)\u0000"' "$work/env.json")
  rc=0
  out=$(env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/github_output" "${envs[@]}" bash "$work/cmd" 2>&1) || rc=$?
}
# arg CALL N -> the Nth argument (1-based) of gh call CALL ("" if that call never happened)
arg() { [[ -f "$GH_LOG/$1" ]] || return 0; python3 -c 'import sys;print(open(sys.argv[1],"rb").read().split(b"\0")[int(sys.argv[2])-1].decode(),end="")' "$GH_LOG/$1" "$2"; }
# field CALL KEY -> the value passed as -f/-F KEY=VALUE in gh call CALL
field() { [[ -f "$GH_LOG/$1" ]] || return 0; python3 -c '
import sys
a=open(sys.argv[1],"rb").read().split(b"\0")[:-1]
for i,x in enumerate(a):
    if x in (b"-f",b"-F") and a[i+1].decode().split("=",1)[0]==sys.argv[2]:
        print(a[i+1].decode().split("=",1)[1],end=""); break
' "$GH_LOG/$1" "$2"; }
expect() { # NAME GOT WANT
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "got:  $2"$'\n'"want: $3"$'\n'"$out"; fi
}

# ── Create-Deployment ─────────────────────────────────────────────────────────
run_action Create-Deployment repo=o/r ref="$HOSTILE" environment=prod description="$HOSTILE" \
  task=deploy workflow="$HOSTILE" workflow_details="$HOSTILE" workflow_url=u initial_state=queued
expect "Create-Deployment runs"                         "$rc" 0
expect "Create-Deployment: ref passed literally"         "$(field 1 ref)" "$HOSTILE"
expect "Create-Deployment: description passed literally" "$(field 1 description)" "$HOSTILE"
expect "Create-Deployment: payload keeps the workflow"   "$(field 1 payload | jq -r .workflow)" "$HOSTILE"
expect "Create-Deployment: prod is a production env"     "$(field 1 production_environment)" "true"
expect "Create-Deployment: id reaches the outputs"       "$(grep '^Deployment_ID=' "$work/github_output")" "Deployment_ID=42"

# ── Get-Deployment ────────────────────────────────────────────────────────────
run_action Get-Deployment repo=o/r ref="$HOSTILE" environment='a b' status=success
expect "Get-Deployment runs"                          "$rc" 0
expect "Get-Deployment: query values URL-encoded"     "$(arg 1 2)" \
  "repos/o/r/deployments?ref=$(jq -rn --arg v "$HOSTILE" '$v|@uri')&environment=a%20b"
expect "Get-Deployment: status filter keeps the match" "$(grep '^Deployment_ID=' "$work/github_output")" "Deployment_ID=42"
run_action Get-Deployment repo=o/r status='x" or "y'
expect "Get-Deployment: a quote in status cannot break the filter" "$rc" 0
expect "Get-Deployment: odd status matches nothing"  "$(grep '^Deployments=' "$work/github_output")" "Deployments=[]"
run_action Get-Deployment repo=o/r id=42
expect "Get-Deployment: by id"                        "$(arg 1 2)" "repos/o/r/deployments/42"

# ── Set-Deployment-Status ─────────────────────────────────────────────────────
run_action Set-Deployment-Status repo=o/r deployment_id=42 state=success description="$HOSTILE"
expect "Set-Deployment-Status runs"                   "$rc" 0
expect "Set-Deployment-Status: path"                  "$(arg 1 2)" "repos/o/r/deployments/42/statuses"
expect "Set-Deployment-Status: description literal"   "$(field 1 description)" "$HOSTILE"

# ── Set-Prod-Version ──────────────────────────────────────────────────────────
run_action Set-Prod-Version repo=o/r release_tag="$HOSTILE" rc_tag='rc-"1"'
expect "Set-Prod-Version runs"                        "$rc" 0
expect "Set-Prod-Version: ref literal"                "$(field 1 ref)" "$HOSTILE"
expect "Set-Prod-Version: payload is valid JSON with both tags" \
  "$(field 1 payload | jq -c '[.release_tag, .rc_tag]')" "$(jq -nc --arg a "$HOSTILE" '[$a, "rc-\"1\""]')"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
