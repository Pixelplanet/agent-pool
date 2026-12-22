#!/usr/bin/env bash
# agent-pool guard against committing generated data. Installed in every worker VM as the
# pre-commit and pre-push hook (core.hooksPath); the repo's own hooks still run afterwards.
# Refuses files over AGENT_POOL_MAX_FILE_MB and commits/pushes adding over AGENT_POOL_MAX_COMMIT_MB,
# unless the job allows large files (AGENT_POOL_ALLOW_LARGE=1, set by agentctl).
# pre-push also catches commits made with --no-verify. A guard against accidents, not a sandbox.
set -uo pipefail
name=$(basename "$0")
max_file=${AGENT_POOL_MAX_FILE_MB:-5}; max_total=${AGENT_POOL_MAX_COMMIT_MB:-20}
mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }
refuse() {
  {
    echo "agent-pool: refused: $1"
    echo "agent-pool: generated output, data sets and build artifacts don't belong in the repository."
    echo "agent-pool: Remove them from the commit (git rm --cached FILE, or git reset --soft to undo commits),"
    echo "agent-pool: add them to .gitignore, and say in result.md what you left out and how to regenerate it."
    echo "agent-pool: Large files may only be committed when the brief explicitly allows them."
  } >&2
  exit 1
}
# stdin: "size path" lines. $1: what is being checked (for the message)
check() {
  local what=$1 total=0 big="" size path
  while read -r size path; do
    [[ "$size" =~ ^[0-9]+$ ]] || continue
    total=$((total + size))
    (( size > max_file * 1048576 )) && big+="    $path ($(mb "$size") MB)"$'\n'
  done
  [[ -z "$big" ]] || refuse "$what has files over $max_file MB:"$'\n'"${big%$'\n'}"
  (( total <= max_total * 1048576 )) || refuse "$what adds $(mb "$total") MB in total (limit $max_total MB)"
  return 0
}
input=""
[[ "$name" == pre-push ]] && input=$(cat)
if [[ "${AGENT_POOL_ALLOW_LARGE:-}" != 1 ]]; then
  case "$name" in
    pre-commit)
      git diff --cached --name-only --diff-filter=AM -z \
        | while IFS= read -r -d '' f; do printf '%s %s\n' "$(git cat-file -s ":$f" 2>/dev/null || echo 0)" "$f"; done \
        | check "this commit" || exit 1;;
    pre-push)
      # Every object the push adds that no remote branch has yet.
      while read -r _lref lsha _rref _rsha; do
        [[ -n "${lsha:-}" && "$lsha" != *[!0]* ]] && continue   # deleting a branch
        [[ -n "${lsha:-}" ]] || continue
        git rev-list --objects "$lsha" --not --remotes 2>/dev/null \
          | git cat-file --batch-check='%(objecttype) %(objectsize) %(rest)' 2>/dev/null \
          | awk '$1 == "blob" { $1 = ""; sub(/^ /, ""); print }' \
          | check "this push" || exit 1
      done <<<"$input";;
  esac
fi
# The repository's own hook, if it has one.
dir=$(git config --local core.hooksPath 2>/dev/null) || dir=""
[[ -n "$dir" ]] || dir="$(git rev-parse --git-dir)/hooks"
if [[ -x "$dir/$name" ]]; then
  if [[ "$name" == pre-push ]]; then printf '%s\n' "$input" | "$dir/$name" "$@"; exit $?; fi
  exec "$dir/$name" "$@"
fi
exit 0
