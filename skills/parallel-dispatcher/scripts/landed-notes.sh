#!/usr/bin/env bash
# List the docs notes of runs that landed on main after <base>: the rules a
# worker must pick up after rebasing from <base> onto origin/<main>.
#
# Usage: landed-notes.sh <run_file> <base>
#   <run_file>  the caller's run record (locates the repo; excluded from output)
#   <base>      the commit the caller was on before rebasing, e.g. captured with
#               BASE=$(git merge-base HEAD origin/<main>)
# Prints one "landed: #<issue> <sha> docs=<docs>" line per run, then
# "urgent: N". Unmerged runs are never listed: their notes are not rules yet.
set -euo pipefail

run_file="${1:?usage: landed-notes.sh <run_file> <base>}"
base="${2:?usage: landed-notes.sh <run_file> <base>}"
[ -f "$run_file" ] || { echo "error: run file not found: $run_file" >&2; exit 2; }
runs_dir="$(cd "$(dirname "$run_file")" && pwd)"
[ "$(basename "$runs_dir")" = runs ] || { echo "error: not a run record: $run_file" >&2; exit 2; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PD_ROOT="$(dirname "$(dirname "$(dirname "$runs_dir")")")"
. "$here/common.sh"

head_ref="origin/$(main_branch)"
self="$runs_dir/$(basename "$run_file")"
git -C "$ROOT" cat-file -e "$base^{commit}" 2>/dev/null || { echo "error: unknown base commit: $base" >&2; exit 2; }

# Landed since base = reachable from head_ref but not from base. One rev-list
# and one cat-file --batch-check for all records instead of two merge-base
# calls per record (the runs dir grows without bound).
declare -A landed=()
while read -r c; do landed["$c"]=1; done < <(git -C "$ROOT" rev-list "$base..$head_ref")
merged="$(run_index | awk -F$'\037' -v self="$self" '$1 != self && $8 != ""')"
declare -A full_of=()
if [ -n "$merged" ]; then
  n=0
  while read -r full type; do
    n=$((n + 1))
    [ "$type" = "commit" ] && full_of["$n"]="$full"
  done < <(awk -F$'\037' '{ print $8 "^{commit}" }' <<<"$merged" |
    git -C "$ROOT" cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null)
fi

urgent=0
n=0
while IFS=$'\037' read -r f status kind slot b issue attempts sha docs task; do
  [ -n "$f" ] || continue
  n=$((n + 1))
  full="${full_of[$n]:-}"
  [ -n "$full" ] && [ -n "${landed[$full]:-}" ] || continue
  if [ -n "$issue" ]; then label="#$issue"; else label="$kind"; fi
  echo "landed: $label ${sha:0:9} docs=${docs:-none}"
  case "$docs" in urgent*) urgent=$((urgent + 1)) ;; esac
done <<<"$merged"
echo "urgent: $urgent"
