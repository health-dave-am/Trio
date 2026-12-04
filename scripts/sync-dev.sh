#!/usr/bin/env bash
#
# Bring the fork's base branch into lockstep with upstream, rebase the current
# work branch onto it, and confirm the patches in patches/ still apply.
#
# The work branch must be the base branch plus commits that only add files
# (patches/, this script), so the rebase itself should never conflict; the
# script refuses to touch a branch that modifies or deletes upstream files.
# What can break is a patch no longer matching the upstream source; this
# script reports that before a CI build does. See patches/01-CriticalAlerts.md.
#
# Usage: scripts/sync-dev.sh [--push]
#
#   --push   After a clean sync and patch check, force-push the rebased work
#            branch to the fork (--force-with-lease). Without it the work
#            branch stays local.
#
# The base branch is always pushed to the fork; that push is a fast-forward
# and fails rather than overwrite anything.
#
# Environment overrides: UPSTREAM_REMOTE (upstream), ORIGIN_REMOTE (origin),
# BASE_BRANCH (dev).

set -euo pipefail

UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
ORIGIN_REMOTE="${ORIGIN_REMOTE:-origin}"
BASE_BRANCH="${BASE_BRANCH:-dev}"
push_work_branch=false
scratch=""

die() {
  echo "error: $*" >&2
  exit 1
}

step() {
  echo
  echo "==> $*"
}

for arg in "$@"; do
  case "$arg" in
    --push) push_work_branch=true ;;
    -h | --help)
      sed -n '3,23p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done

cd "$(git rev-parse --show-toplevel)"

# Applies patches/ the way CI does (.github/workflows/build_trio.yml), but
# into a throwaway index so the working tree is never touched. CI applies the
# files one after another, so a later patch sees the earlier ones; a plain
# `git apply --check` would test each against the unpatched tree instead.
check_patches() {
  local files=() file
  shopt -s nullglob
  files=(./patches/*)
  shopt -u nullglob
  if [ "${#files[@]}" -eq 0 ]; then
    echo "patches/ is empty; nothing to check."
    return 0
  fi

  # CI feeds every file in patches/ to `git apply`, which finds and applies
  # diff text even inside a Markdown file. Notes must never carry any.
  for file in "${files[@]}"; do
    case "$file" in
      *.patch) continue ;;
    esac
    if [ -n "$(git apply --numstat --allow-empty "$file")" ]; then
      die "$file is not a .patch file but contains diff text; CI would apply it."
    fi
  done

  scratch="$(mktemp -d)"
  trap '[ -z "$scratch" ] || rm -rf -- "$scratch"' EXIT
  GIT_INDEX_FILE="$scratch/index" git read-tree HEAD
  GIT_INDEX_FILE="$scratch/index" \
    git apply --cached --allow-empty -v --whitespace=fix "${files[@]}" ||
    die "patches no longer apply to $(git rev-parse --short HEAD); see patches/01-CriticalAlerts.md."
}

for name in "$UPSTREAM_REMOTE" "$ORIGIN_REMOTE" "$BASE_BRANCH"; do
  case "$name" in
    -* | "") die "invalid remote or branch name: '$name'" ;;
  esac
done
git check-ref-format --branch "$BASE_BRANCH" > /dev/null ||
  die "BASE_BRANCH is not a valid branch name: $BASE_BRANCH"
git remote get-url "$UPSTREAM_REMOTE" > /dev/null ||
  die "no such remote: $UPSTREAM_REMOTE"
git remote get-url "$ORIGIN_REMOTE" > /dev/null ||
  die "no such remote: $ORIGIN_REMOTE"

branch="$(git symbolic-ref --quiet --short HEAD)" ||
  die "HEAD is detached; check out the work branch first."
[ "$branch" != "$BASE_BRANCH" ] ||
  die "on $BASE_BRANCH; check out the work branch that carries patches/."
[ -z "$(git status --porcelain)" ] ||
  die "working tree is not clean; commit or stash first."

upstream_ref="refs/remotes/$UPSTREAM_REMOTE/$BASE_BRANCH"
base_ref="refs/heads/$BASE_BRANCH"

step "Fetching $UPSTREAM_REMOTE/$BASE_BRANCH"
git fetch "$UPSTREAM_REMOTE" "+refs/heads/$BASE_BRANCH:$upstream_ref"

# Rebasing and force-pushing is only safe for a branch that adds files on top
# of the base. Anything else (main, a feature branch) is not a work branch.
fork_point="$(git merge-base "$upstream_ref" HEAD)" ||
  die "$branch shares no history with $UPSTREAM_REMOTE/$BASE_BRANCH."
[ -z "$(git diff --name-only --diff-filter=a "$fork_point" HEAD)" ] ||
  die "$branch modifies or deletes upstream files; this script only handles branches that add files."

step "Fast-forwarding $BASE_BRANCH to $UPSTREAM_REMOTE/$BASE_BRANCH"
# A branch checked out in another worktree cannot be moved from here, so the
# fast-forward runs inside whichever worktree holds it.
base_worktree="$(
  git worktree list --porcelain |
    awk -v ref="$base_ref" '
      /^worktree / { path = substr($0, 10) }
      $1 == "branch" && $2 == ref { print path }
    '
)"
if [ -n "$base_worktree" ]; then
  base_before="$(git rev-parse "$base_ref")"
  git -C "$base_worktree" merge --ff-only "$upstream_ref" ||
    die "$BASE_BRANCH in $base_worktree cannot fast-forward; it has diverged from upstream or has local changes."
  [ "$base_before" = "$(git rev-parse "$base_ref")" ] ||
    echo "Submodules in $base_worktree are left as they were; update them there if you build from it."
elif git show-ref --verify --quiet "$base_ref"; then
  git merge-base --is-ancestor "$base_ref" "$upstream_ref" ||
    die "$BASE_BRANCH has commits that are not in $UPSTREAM_REMOTE/$BASE_BRANCH; it must stay in lockstep."
  git update-ref "$base_ref" "$upstream_ref"
else
  git branch "$BASE_BRANCH" "$upstream_ref"
fi

step "Pushing $BASE_BRANCH to $ORIGIN_REMOTE"
git push "$ORIGIN_REMOTE" "$base_ref:$base_ref"

step "Rebasing $branch onto $BASE_BRANCH"
git rebase "$base_ref" ||
  die "rebase stopped; resolve it, run 'git rebase --continue', then re-run this script."
# Only touches submodules already initialized in this worktree.
git submodule update --recursive

step "Checking that patches/ still applies"
check_patches

if [ "$push_work_branch" = true ]; then
  step "Pushing $branch to $ORIGIN_REMOTE"
  git push --force-with-lease --force-if-includes --set-upstream \
    "$ORIGIN_REMOTE" "refs/heads/$branch:refs/heads/$branch"
else
  echo
  echo "Not pushing $branch; re-run with --push to publish it."
fi

echo
echo "Done: $branch is $BASE_BRANCH ($(git rev-parse --short "$base_ref")) plus $(git rev-list --count "$base_ref..HEAD") commit(s)."
