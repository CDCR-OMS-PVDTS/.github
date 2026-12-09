#!/usr/bin/env bash
# Put tag $TAG on the commit that $REF names, in GitHub repo $REPO.
#
# Spends as little of the token's REST API quota as possible. Every PVDTS
# pipeline shares one PAT user, and GitHub limits that user to a fixed number of
# REST calls an hour; when it runs out, every tag and deployment job fails with
# HTTP 403 until the hour resets.
#   - Lookups use `git ls-remote`, which does not count against the REST quota.
#   - The only REST call is the write: none when the tag is already right.
#   - A rate-limited write waits for the quota to reset (up to
#     RATE_LIMIT_WAIT_MINUTES) instead of failing, or retrying straight
#     into the limit.
# Inputs (environment): REPO (owner/name), REF (tag, branch or commit sha),
# TAG, RATE_LIMIT_WAIT_MINUTES (default 10), and the token in GH_TOKEN.
set -euo pipefail

: "${REPO:?REPO is not set}" "${REF:?REF is not set}" "${TAG:?TAG is not set}"
token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$token" ]] || { echo "::error::Set-Git-Tag needs a token in GH_TOKEN"; exit 1; }
max_wait=$(( ${RATE_LIMIT_WAIT_MINUTES:-10} * 60 ))
server="${GITHUB_SERVER_URL:-https://github.com}"
remote="${server}/${REPO}.git"

# Authenticate git through the environment, so the token is never on a command
# line or in a URL.
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="http.${server}/.extraheader"
GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$token" | base64 | tr -d '\n')"
export GIT_CONFIG_VALUE_0

# Print the commit a ref resolves to on the remote, or nothing. An annotated
# tag is peeled to its commit. Fails the step on a real git error (auth, network).
remote_commit() {
  local out
  out=$(git ls-remote "$remote" "$1" "$1^{}") \
    || { echo "::error::git ls-remote $REPO $1 failed (token, permissions or network)" >&2; return 1; }
  awk -v r="$1" '$2 == r "^{}" { p = $1 } $2 == r { d = $1 } END { print (p != "" ? p : d) }' <<<"$out"
}

# Run `gh api ARGS...`. On a rate limit, wait and try again (at most 3 retries,
# never longer in total than RATE_LIMIT_WAIT_MINUTES). Any other error is printed
# in full and fails. /rate_limit itself does not count against the quota.
waited=0
gh_api() {
  local attempt err out rc wait remaining reset
  for attempt in 1 2 3 4; do
    err=$(mktemp)
    rc=0; out=$(gh api "$@" 2>"$err") || rc=$?
    if [[ $rc -eq 0 ]]; then rm -f "$err"; [[ -z "$out" ]] || printf '%s\n' "$out"; return 0; fi
    if ! grep -qiE 'rate limit|abuse detection' "$err"; then
      echo "::error::gh api ${*: -1} failed: $(cat "$err")" >&2; rm -f "$err"; return 1
    fi
    if [[ $attempt -eq 4 ]]; then
      echo "::error::GitHub API still rate-limited after 3 retries: $(cat "$err")" >&2; rm -f "$err"; return 1
    fi
    rm -f "$err"
    read -r remaining reset < <(gh api rate_limit --jq '"\(.resources.core.remaining) \(.resources.core.reset)"' 2>/dev/null || echo "? 0")
    if [[ "$remaining" == "0" && "$reset" -gt 0 ]]; then
      wait=$(( reset - $(date +%s) + 5 ))           # primary limit: wait for the hourly reset
    else
      wait=$(( 60 * (1 << (attempt - 1)) ))         # secondary limit: 60 s, 120 s, 240 s
    fi
    (( wait > 0 )) || wait=5
    if (( waited + wait > max_wait )); then
      if [[ "$remaining" == "0" ]]; then
        echo "::error::GitHub API quota for this token is used up until $(date -u -d "@$reset" +%H:%M 2>/dev/null || echo '?') UTC; not waiting longer than ${max_wait}s (input rate_limit_wait_minutes). Re-run this job after the reset." >&2
      else
        echo "::error::GitHub secondary rate limit (too many requests in a short time); still limited after waiting ${waited}s of ${max_wait}s (input rate_limit_wait_minutes). Re-run this job in a few minutes." >&2
      fi
      return 1
    fi
    if [[ "$remaining" == "0" ]]; then
      echo "::warning::GitHub API quota for this token is used up; waiting ${wait}s for the hourly reset (retry $attempt of 3)" >&2
    else
      echo "::warning::GitHub secondary rate limit; backing off ${wait}s (retry $attempt of 3)" >&2
    fi
    sleep "$wait"; waited=$(( waited + wait ))
  done
}

#*************************
# Find the commit the ref points at: a tag (preferred), a branch, or a sha
#*************************
echo "Ref: $REF"
sha=$(remote_commit "refs/tags/$REF")
if [[ -n "$sha" ]]; then
  echo "  is a tag, at commit $sha"
else
  sha=$(remote_commit "refs/heads/$REF")
  if [[ -n "$sha" ]]; then
    echo "  is a branch, at commit $sha"
  elif [[ "$REF" =~ ^[0-9a-fA-F]{40}$ ]]; then
    sha="${REF,,}"
    echo "  is a commit: $sha"
  else
    # Short sha or another name git cannot list: one REST lookup.
    url_ref=$(jq -rn --arg v "$REF" '$v|@uri')
    err=$(mktemp); rc=0
    sha=$(gh api "repos/$REPO/commits/$url_ref" --jq '.sha' 2>"$err") || rc=$?
    if [[ $rc -ne 0 ]]; then
      if grep -qE 'HTTP 404|No commit found' "$err"; then
        rm -f "$err"; echo "::error::Ref '$REF' is not a tag, branch or commit in $REPO"; exit 1
      fi
      echo "::error::gh api repos/$REPO/commits/$url_ref failed: $(cat "$err")"; rm -f "$err"; exit 1
    fi
    rm -f "$err"
    echo "  is a commit: $sha"
  fi
fi

#*************************
# Add the tag, or move it if it already exists at a different commit
#*************************
tag_sha=$(remote_commit "refs/tags/$TAG")
if [[ -z "$tag_sha" ]]; then
  echo "Tag $TAG does not exist yet; creating it at $sha"
  gh_api --method POST \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -f "ref=refs/tags/$TAG" -f "sha=$sha" \
    --jq '"Created \(.ref) at \(.object.sha)"' \
    "/repos/$REPO/git/refs"
elif [[ "$tag_sha" != "$sha" ]]; then
  echo "Tag $TAG already exists at $tag_sha; moving it to $sha"
  gh_api --method PATCH \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -f "sha=$sha" -F "force=true" \
    --jq '"Moved \(.ref) to \(.object.sha)"' \
    "/repos/$REPO/git/refs/tags/$(jq -rn --arg v "$TAG" '$v|@uri')"
else
  echo "Tag $TAG already exists at $sha; nothing to do"
fi
