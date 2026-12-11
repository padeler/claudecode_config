#!/usr/bin/env bash
# Report scout state for the current project: shared lock, active/stale scans,
# any in-flight dispatch run, focus areas already covered, current backlog size,
# worktree cleanliness.
# Read-only except for creating the state dir and the git exclude entry.
set -euo pipefail

STALE_MINUTES="${SCOUT_STALE_MINUTES:-45}"
COOLDOWN_DAYS="${SCOUT_AREA_COOLDOWN_DAYS:-7}"
BACKLOG_MAX="${SCOUT_BACKLOG_MAX:-15}"
REVIEW_DAYS="${SCOUT_REVIEW_WINDOW_DAYS:-7}"
REVIEW_MAX_COMMITS="${SCOUT_REVIEW_MAX_COMMITS:-20}"
MUTEX="$HOME/.claude/lib/agent-mutex.sh"
. "$HOME/.claude/lib/record-index.sh"

root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
dir="$root/.claude/scout"
scans="$dir/scans"
mkdir -p "$scans"

is_git=0
if git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then
  is_git=1
  # Keep scout state out of the repo without dirtying a tracked .gitignore.
  exclude="$(git -C "$root" rev-parse --git-path info/exclude)"
  # --git-path may return a path relative to the repo root, not to cwd.
  case "$exclude" in /*) ;; *) exclude="$root/$exclude" ;; esac
  mkdir -p "$(dirname "$exclude")"
  if ! grep -qxF '.claude/scout/' "$exclude" 2>/dev/null; then
    echo '.claude/scout/' >>"$exclude"
  fi
fi

main_branch="main"
if [ "$is_git" -eq 1 ]; then
  head_ref="$(git -C "$root" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [ -n "$head_ref" ]; then
    main_branch="${head_ref##*/}"
  elif ! git -C "$root" show-ref --verify --quiet refs/heads/main && \
       git -C "$root" show-ref --verify --quiet refs/heads/master; then
    main_branch="master"
  fi
fi

echo "root: $root"
echo "main_branch: $main_branch"
echo "stale_after_minutes: $STALE_MINUTES"
echo "area_cooldown_days: $COOLDOWN_DAYS"

# Lock and peer activity come from the mutex shared with the dispatcher skill:
# only one of the two may have an agent in flight per project.
bash "$MUTEX" lock
bash "$MUTEX" peer dispatch

now="$(date -u +%s)"
active=0
index="$(record_index "$scans" status updated area found)"
while IFS=$'\037' read -r f status updated area found; do
  [ -n "$f" ] || continue
  [ "$status" = "running" ] || continue
  active=1
  ts="$(date -u -d "$updated" +%s 2>/dev/null || echo 0)"
  age=$(( (now - ts) / 60 ))
  # Unparseable, in the future (clock skew / hand-edited), or simply old ->
  # nobody is credibly heartbeating this scan.
  if [ "$ts" -eq 0 ] || [ "$age" -lt 0 ] || [ "$age" -ge "$STALE_MINUTES" ]; then
    state=STALE
  else
    state=FRESH
  fi
  echo "scan: $state age_min=$age file=$f area=$area"
done <<<"$index"
[ "$active" -eq 1 ] || echo "scan: none active"

# Coverage: last finished scan per area, newest first. Areas listed here are on
# cooldown unless nothing else is left.
cutoff=$(( now - COOLDOWN_DAYS * 86400 ))
while IFS=$'\037' read -r f status updated area found; do
  [ -n "$f" ] || continue
  [ "$status" = "running" ] && continue
  ts="$(date -u -d "$updated" +%s 2>/dev/null || echo 0)"
  fresh=cold
  [ "$ts" -gt "$cutoff" ] && fresh=cooldown
  echo "covered: $area $fresh last=$updated status=$status found=${found:-0}"
done <<<"$index" | sort -u

todo="$root/TODOs.md"
todo_items=0
if [ -f "$todo" ]; then
  todo_items="$(grep -c '^[[:space:]]*- \[ \]' "$todo" 2>/dev/null || true)"
  todo_items="${todo_items:-0}"
  echo "todos_file: $todo open_items=$todo_items"
else
  echo "todos_file: none"
fi

# The project "uses GitHub issues" when gh works here and the repo has issues
# enabled. That decides where findings are filed.
gh_issues=0
gh_enabled=false
if command -v gh >/dev/null 2>&1 && [ "$is_git" -eq 1 ] && \
   gh repo view --json hasIssuesEnabled --jq '.hasIssuesEnabled' 2>/dev/null | grep -qx true; then
  gh_enabled=true
  gh_issues="$(gh issue list --state open --limit 200 --json number --jq 'length' 2>/dev/null || echo 0)"
  echo "gh: available issues_enabled=true open_issues=$gh_issues"
else
  echo "gh: unavailable"
fi

if [ "$gh_enabled" = true ]; then
  echo "output: github-issues"
  open_items="$gh_issues"
else
  echo "output: todos-md path=$todo"
  open_items="$todo_items"
fi

if [ "$open_items" -ge "$BACKLOG_MAX" ]; then
  echo "backlog: FULL open_items=$open_items max=$BACKLOG_MAX"
else
  echo "backlog: ok open_items=$open_items max=$BACKLOG_MAX"
fi

# Reviewer lens: completed `review` scans cover one contiguous block (from, to]
# of the main branch's first-parent history (`from` = root means "from the
# first commit"). The next window extends that block: forward to the tip when
# there are unreviewed merges, otherwise one window further back in time.
review_window() {
  local ref="$main_branch"
  if git -C "$root" rev-parse --verify --quiet "refs/remotes/origin/$main_branch" >/dev/null; then
    # Prefer origin when it is ahead: workers may push without updating local main.
    if ! git -C "$root" rev-parse --verify --quiet "refs/heads/$main_branch" >/dev/null || \
       git -C "$root" merge-base --is-ancestor "$main_branch" "origin/$main_branch"; then
      ref="origin/$main_branch"
    fi
  fi
  local head
  if ! head="$(git -C "$root" rev-parse --verify --quiet "$ref^{commit}")"; then
    echo "review: unavailable reason=no-$main_branch-branch"
    return
  fi
  echo "review_ref: $ref"

  # Block bounds: newest `to` and oldest `from` (by commit time) of completed
  # review scans whose commits still exist and are on this history.
  local hw="" hw_t=0 lw="" lw_t="" f status area from to t
  while IFS=$'\037' read -r f status area from to; do
    [ -n "$f" ] && [ "$area" = "review" ] && [ "$status" = "completed" ] || continue
    if [ -n "$to" ] && git -C "$root" merge-base --is-ancestor "$to" "$head" 2>/dev/null; then
      t="$(git -C "$root" log -1 --format=%ct "$to")"
      [ "$t" -gt "$hw_t" ] && { hw="$to"; hw_t="$t"; }
    fi
    if [ "$from" = "root" ]; then
      lw="root"; lw_t=0
    elif [ -n "$from" ] && git -C "$root" merge-base --is-ancestor "$from" "$head" 2>/dev/null; then
      t="$(git -C "$root" log -1 --format=%ct "$from")"
      if [ -z "$lw_t" ] || [ "$t" -lt "$lw_t" ]; then lw="$from"; lw_t="$t"; fi
    fi
  done <<<"$(record_index "$scans" status area review_from review_to)"

  local dir range_from range_to commits
  if [ -z "$hw" ]; then
    # First review: the last REVIEW_DAYS of merges.
    dir=forward
    range_to="$head"
    range_from="$(git -C "$root" rev-list -1 --first-parent --before="$REVIEW_DAYS days ago" "$head")"
    [ -n "$range_from" ] || range_from=root
  elif [ "$hw" != "$head" ]; then
    dir=forward; range_from="$hw"; range_to="$head"
  elif [ "$lw" = "root" ]; then
    echo "review: exhausted reviewed=root..$hw"
    return
  else
    # Everything since the block is reviewed: step one window back from it.
    dir=backward
    range_to="$lw"
    # Newest commit older than the window; none means the window reaches the root.
    range_from="$(git -C "$root" rev-list -1 --first-parent --before="@$(( lw_t - REVIEW_DAYS * 86400 ))" "$lw")"
    [ -n "$range_from" ] || range_from=root
  fi

  # Cap the window, keeping the commits adjacent to the reviewed block.
  local spec="$range_to"
  [ "$range_from" = "root" ] || spec="$range_from..$range_to"
  commits="$(git -C "$root" rev-list --count --first-parent "$spec")"
  if [ "$commits" -gt "$REVIEW_MAX_COMMITS" ]; then
    if [ "$dir" = forward ]; then
      range_to="$(git -C "$root" rev-list --first-parent --reverse "$spec" | sed -n "${REVIEW_MAX_COMMITS}p")"
    else
      range_from="$(git -C "$root" rev-list --first-parent "$spec" | sed -n "$(( REVIEW_MAX_COMMITS + 1 ))p")"
    fi
    commits="$REVIEW_MAX_COMMITS"
  fi
  echo "review: $dir from=$range_from to=$range_to commits=$commits reviewed=${lw:-none}..${hw:-none}"
}

if [ "$is_git" -eq 1 ]; then
  review_window
else
  echo "review: unavailable reason=not-git"
fi

if [ "$is_git" -eq 1 ]; then
  echo "current_branch: $(git -C "$root" rev-parse --abbrev-ref HEAD)"
  if [ -n "$(git -C "$root" status --porcelain)" ]; then
    echo "worktree: dirty"
  else
    echo "worktree: clean"
  fi
fi
