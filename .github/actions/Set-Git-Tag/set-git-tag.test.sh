#!/usr/bin/env bash
# Offline tests for set-git-tag.sh: fake `git` and `gh` on PATH, no network, no
# token. Run: bash .github/actions/Set-Git-Tag/set-git-tag.test.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

MAIN=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222
TAGOBJ=3333333333333333333333333333333333333333

# Fake git: `ls-remote URL PATTERN...` prints the matching lines of $FAKE_REFS.
cat >"$work/bin/git" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == "ls-remote" ]] || { echo "fake git: unexpected $*" >&2; exit 2; }
[[ -z "${FAKE_GIT_FAIL:-}" ]] || { echo "fatal: Authentication failed" >&2; exit 128; }
shift 2
for p in "$@"; do grep -F "	$p" <<<"$FAKE_REFS" | awk -F'\t' -v p="$p" '$2 == p' ; done
exit 0
EOF

# Fake gh: records every call; writes fail $FAKE_LIMIT times with a rate-limit
# error; `api rate_limit` answers from $FAKE_REMAINING / $FAKE_RESET_IN;
# `api repos/.../commits/X` resolves only $FAKE_SHORT.
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
case " $* " in
  *" rate_limit "*) echo "${FAKE_REMAINING:-0} $(( $(date +%s) + ${FAKE_RESET_IN:-1} ))"; exit 0 ;;
  *" --method "*)
    n=$(grep -c -- '--method' "$CALLS")
    if (( n <= ${FAKE_LIMIT:-0} )); then echo "gh: API rate limit exceeded for user ID 1. (HTTP 403)" >&2; exit 1; fi
    if [[ -n "${FAKE_WRITE_ERR:-}" ]]; then echo "gh: $FAKE_WRITE_ERR" >&2; exit 1; fi
    echo "WRITE $(grep -oE -- '--method [A-Z]+' <<<"$*") $(grep -oE '(sha)=[0-9a-f]+' <<<"$*")"; exit 0 ;;
  *"/commits/"*)
    if [[ -n "${FAKE_SHORT:-}" && "$*" == *"/commits/${FAKE_SHORT%%=*} "* ]]; then echo "${FAKE_SHORT#*=}"; exit 0; fi
    echo "gh: No commit found for SHA: x (HTTP 422)" >&2; exit 1 ;;
esac
echo "fake gh: unexpected $*" >&2; exit 2
EOF
chmod +x "$work/bin/git" "$work/bin/gh"

pass=0; fail=0
# run NAME EXPECTED_EXIT EXPECTED_OUTPUT EXPECTED_GH_WRITES [ENV=VAL...]
# EXPECTED_OUTPUT: one or more extended regexes joined by " @@ ", each of which
# must match some line of the output.
run() {
  local name="$1" want_rc="$2" want_out="$3" want_writes="$4"; shift 4
  export CALLS="$work/calls"; : >"$CALLS"
  local out rc=0
  out=$(env PATH="$work/bin:$PATH" GH_TOKEN=test REPO=o/r \
    FAKE_REFS="$(printf '%s\trefs/heads/main\n%s\trefs/tags/v1\n%s\trefs/tags/ann\n%s\trefs/tags/ann^{}\n' "$MAIN" "$MAIN" "$TAGOBJ" "$OLD")" \
    "$@" bash "$here/set-git-tag.sh" 2>&1) || rc=$?
  local writes; writes=$(grep -c -- '--method' "$CALLS")
  local ok=1 pat
  while IFS= read -r pat; do grep -qE -- "$pat" <<<"$out" || ok=0; done < <(sed 's/ @@ /\n/g' <<<"$want_out")
  if [[ $rc -eq $want_rc && $ok -eq 1 && $writes -eq $want_writes ]]; then
    pass=$((pass + 1)); echo "ok   $name"
  else
    fail=$((fail + 1)); echo "FAIL $name (exit $rc, want $want_rc; writes $writes, want $want_writes)"; sed 's/^/     | /' <<<"$out"
  fi
}

run "full sha, new tag: one write, no lookups"   0 "is a commit: $MAIN.* @@ WRITE --method POST sha=$MAIN" 1 REF=$MAIN TAG=new
run "branch ref resolves through git"            0 "is a branch, at commit $MAIN" 1 REF=main TAG=new
run "tag ref wins over a branch of the same name" 0 "is a tag, at commit $MAIN" 1 REF=v1 TAG=new
run "annotated tag ref is peeled to its commit"  0 "is a tag, at commit $OLD" 1 REF=ann TAG=new
run "tag already at the commit: no write"        0 "already exists at $MAIN; nothing to do" 0 REF=$MAIN TAG=v1
run "annotated tag already at the commit"        0 "nothing to do" 0 REF=$OLD TAG=ann
run "tag elsewhere: moved with PATCH"            0 "moving it to $OLD.* @@ WRITE --method PATCH sha=$OLD" 1 REF=$OLD TAG=v1
run "short sha: one REST lookup"                 0 "is a commit: $MAIN" 1 REF=1111111 TAG=new FAKE_SHORT=1111111=$MAIN
run "unknown ref: clear error, no write"         1 "Ref 'nope' is not a tag, branch or commit in o/r" 0 REF=nope TAG=new
run "prefix of a tag is not that tag"            1 "Ref 'v' is not a tag, branch or commit" 0 REF=v TAG=new
run "git failure (token/network) fails the step" 1 "git ls-remote o/r .* failed" 0 REF=main TAG=new FAKE_GIT_FAIL=1
run "missing token fails before any call"        1 "needs a token in GH_TOKEN" 0 REF=main TAG=new GH_TOKEN=
run "quota used up: waits for reset, retries"    0 "waiting [0-9]+s for the hourly reset.* @@ WRITE --method POST" 2 REF=$MAIN TAG=new FAKE_LIMIT=1 FAKE_RESET_IN=1
run "quota reset too far away: fails, no wait"   1 "used up until .* UTC; not waiting longer than 600s" 1 REF=$MAIN TAG=new FAKE_LIMIT=9 FAKE_RESET_IN=3000
# A ref with a "$" in it is used literally, never shell-expanded (Copilot review on #15): with
# branches "release-$BUILD_NUMBER" and "release-123" both present and BUILD_NUMBER=123, the
# tag must land on the literal branch's commit.
LIT_REFS="$(printf '%s\trefs/heads/release-$BUILD_NUMBER\n%s\trefs/heads/release-123\n' "$OLD" "$MAIN")"
run "a \$ in the ref is not expanded"             0 "is a branch, at commit $OLD @@ WRITE --method POST sha=$OLD" 1 'REF=release-$BUILD_NUMBER' TAG=new BUILD_NUMBER=123 FAKE_REFS="$LIT_REFS"
run "secondary limit past the wait budget fails" 1 "secondary rate limit .* Re-run this job in a few minutes" 1 REF=$MAIN TAG=new FAKE_LIMIT=9 FAKE_REMAINING=42 RATE_LIMIT_WAIT_MINUTES=0
run "other write error is shown in full"         1 "gh api /repos/o/r/git/refs failed: gh: Bad credentials \(HTTP 401\)" 1 REF=$MAIN TAG=new FAKE_WRITE_ERR="Bad credentials (HTTP 401)"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
