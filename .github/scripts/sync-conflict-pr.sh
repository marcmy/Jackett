#!/usr/bin/env bash
# Opens or updates a pull request for resolving upstream merge conflicts in GitHub's web editor.
#
# The PR head is the upstream commit plus one bot commit that sets fork-owned paths, generated
# lockfiles and modify/delete conflicts to the fork's version. That leaves only real text
# conflicts, which GitHub's "Resolve conflicts" editor can handle by merging the fork branch in.
#
# Required environment:
#   FORK_BRANCH     branch the PR targets, e.g. master
#   UPSTREAM_REF    already fetched upstream ref, e.g. upstream/master
#   UPSTREAM_NAME   label used in the PR text, e.g. Jackett/Jackett@master
#   GH_TOKEN        token for gh and for pushing; a PAT (SYNC_TOKEN) so pushes may touch workflows and trigger CI
#   GH_REPO         owner/name of this fork
# Optional environment:
#   BASE_SHA        fork commit to merge into (default: origin/$FORK_BRANCH)
#   SYNC_BRANCH     PR head branch (default: upstream-sync)
#   KEEP_FORK_PATHS space-separated paths that always keep the fork's version (default: .github/workflows)
#   LOCKFILES       space-separated generated files that sync-conflicts.yml regenerates
#   MERGE_OPTS      extra git merge options, e.g. -Xrenormalize
#   PR_NOTE         extra markdown appended to the PR description
set -euo pipefail

sync_branch="${SYNC_BRANCH:-upstream-sync}"
base="$(git rev-parse --verify "${BASE_SHA:-origin/$FORK_BRANCH}^{commit}")"
upstream="$(git rev-parse --verify "$UPSTREAM_REF^{commit}")"
read -r -a keep <<< "${KEEP_FORK_PATHS-.github/workflows}"
read -r -a lockfiles <<< "${LOCKFILES:-}"
read -r -a merge_opts <<< "${MERGE_OPTS:-}"
bot=(git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com")

tmp="$(mktemp -d)"
wt="$tmp/worktree"
cleanup() {
    git worktree remove --force "$tmp/refresh" >/dev/null 2>&1 || true
    git worktree remove --force "$wt" >/dev/null 2>&1 || true
    rm -rf "$tmp"
}
trap cleanup EXIT

# A reviewed PR may contain maintainer resolutions or generated lockfile commits.
# Never replace those commits: merge the new upstream tip into a detached worktree
# and publish only a clean, history-preserving update.
refresh_reviewed_pr() {
    local old="$1" pr="$2" branch="$3" refresh marker previous path
    shift 3
    if git merge-base --is-ancestor "$upstream" "$old"; then
        echo "Existing PR #$pr already contains $upstream."
        return 0
    fi
    refresh="$tmp/refresh"
    git worktree add -q --detach "$refresh" "$old"
    if ! git -C "$refresh" -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" merge --no-edit --no-commit --no-ff "$upstream"; then
        git -C "$refresh" rev-parse --verify -q MERGE_HEAD >/dev/null || return 1
    fi
    # Preserve the reviewed branch's exact fork-owned paths, not upstream CI.
    for path in "$@"; do
        git -C "$refresh" rm -r -q -f --ignore-unmatch -- "$path"
        if git cat-file -e "$old:$path" 2>/dev/null; then
            git -C "$refresh" checkout "$old" -- "$path"
        fi
    done
    if [[ -n "$(git -C "$refresh" diff --name-only --diff-filter=U)" ]]; then
        git -C "$refresh" merge --abort
        marker="Upstream $upstream could not be merged into the reviewed PR without new conflicts."
        previous="$(gh pr view "$pr" --repo "$GH_REPO" --json comments --jq '.comments[].body')"
        if [[ "$previous" != *"$marker"* ]]; then
            gh pr comment "$pr" --repo "$GH_REPO" --body "$marker Existing resolutions were preserved; the sync workflow checks again after this PR merges."
        fi
        echo "::notice::$marker"
        return 0
    fi
    git -C "$refresh" -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" commit -q -m "Merge newer upstream $upstream into reviewed sync PR"
    git -c http.https://github.com/.extraheader= -c credential.helper= \
        -c 'credential.helper=!gh auth git-credential' push origin "$(git -C "$refresh" rev-parse HEAD):refs/heads/$branch"
    gh pr comment "$pr" --repo "$GH_REPO" --body "Synced newer upstream $upstream into this PR without replacing existing resolution commits. Please review the updated diff and checks."
}

in_paths() {
    local file="$1" path
    shift
    for path in "$@"; do
        [[ "$file" == "$path" || "$file" == "$path"/* ]] && return 0
    done
    return 1
}

keep_fork_paths() {
    local path
    for path in "${keep[@]}"; do
        git rm -r -q -f --ignore-unmatch -- "$path"
        if git cat-file -e "$base:$path" 2>/dev/null; then
            git checkout "$base" -- "$path"
        fi
    done
}

git worktree add -q --detach "$wt" "$base"
cd "$wt"

"${bot[@]}" merge --no-commit --no-ff "${merge_opts[@]}" "$upstream" >/dev/null 2>&1 || true
mapfile -t conflicts < <(git diff --name-only --diff-filter=U)
# Modify/delete conflicts have only one of the "ours" (2) and "theirs" (3) stages
mapfile -t deleted < <(git ls-files -u | awk -F'\t' '{ split($1, f, " "); s[$2] = s[$2] f[3] } END { for (p in s) if (s[p] !~ /2/ || s[p] !~ /3/) print p }' | sort)

editable=()
fixed=()
for file in "${conflicts[@]}"; do
    if in_paths "$file" "${keep[@]}"; then
        continue
    elif in_paths "$file" "${lockfiles[@]}" "${deleted[@]}"; then
        fixed+=("$file")
    else
        editable+=("$file")
    fi
done
fixed_deleted=()
for file in "${fixed[@]}"; do
    in_paths "$file" "${deleted[@]}" && fixed_deleted+=("$file")
done

if [[ ${#editable[@]} -eq 0 ]]; then
    # Nothing for the web editor: commit the real merge so sync-conflicts.yml can regenerate lockfiles
    keep_fork_paths
    for file in "${fixed[@]}"; do
        if git cat-file -e ":3:$file" 2>/dev/null && ! in_paths "$file" "${deleted[@]}"; then
            git checkout --theirs -- "$file"
            git add -- "$file"
        elif git cat-file -e ":2:$file" 2>/dev/null; then
            git checkout --ours -- "$file"
            git add -- "$file"
        elif git cat-file -e ":3:$file" 2>/dev/null; then
            git checkout --theirs -- "$file"
            git add -- "$file"
        else
            git rm -q -f --ignore-unmatch -- "$file"
        fi
    done
    "${bot[@]}" commit -q -m "Merge $UPSTREAM_NAME into $FORK_BRANCH"
else
    git merge --abort
    git checkout -q --detach "$upstream"
    keep_fork_paths
    for file in "${fixed[@]}"; do
        if git cat-file -e "$base:$file" 2>/dev/null; then
            git checkout "$base" -- "$file"
        else
            git rm -q -f --ignore-unmatch -- "$file"
        fi
    done
    if ! git diff --cached --quiet; then
        "${bot[@]}" commit -q -m "chore(sync): keep $FORK_BRANCH versions of fork-owned files and non-editable conflicts"
    fi
fi
head="$(git rev-parse HEAD)"
cd - >/dev/null

pr="$(gh pr list --head "$sync_branch" --base "$FORK_BRANCH" --state open --json number --jq '.[0].number // empty')"
old=""
remote="$(git ls-remote --heads origin "refs/heads/$sync_branch")"
if [[ -n "$remote" ]]; then
    git fetch -q origin "refs/heads/$sync_branch"
    old="$(git rev-parse FETCH_HEAD)"
    # Only replace explicitly recognized generated commits; anything else is reviewed.
    reviewed=false
    while IFS=$'\t' read -r email subject; do
        [[ -z "$email" ]] && continue
        if [[ "$email" != "41898282+github-actions[bot]@users.noreply.github.com" ]]; then
            reviewed=true
        elif [[ "$subject" != "Merge $UPSTREAM_NAME into $FORK_BRANCH" && "$subject" != "chore(sync): keep $FORK_BRANCH versions of fork-owned files and non-editable conflicts [skip ci]" && "$subject" != "chore(sync): keep $FORK_BRANCH versions of fork-owned files and non-editable conflicts" ]]; then
            reviewed=true
        fi
    done < <(git log --format='%ae%x09%s' "$old" --not "$upstream" "$base")
    if [[ -n "$pr" && "$reviewed" == true ]]; then
        refresh_reviewed_pr "$old" "$pr" "$sync_branch" "${keep[@]}"
        exit 0
    fi
    if [[ -n "$pr" && "$(git rev-parse "$old^{tree}")" == "$(git rev-parse "$head^{tree}")" ]] && git merge-base --is-ancestor "$upstream" "$old"; then
        echo "$sync_branch is already up to date."
        exit 0
    fi
fi
# Never overwrite a concurrent maintainer or bot update. An empty lease requires
# the branch to be absent; a failed fetch cannot be treated as an absent branch.
git -c http.https://github.com/.extraheader= -c credential.helper= \
    -c 'credential.helper=!gh auth git-credential' push -q \
    --force-with-lease="refs/heads/$sync_branch:$old" origin "$head:refs/heads/$sync_branch"

body="$tmp/body.md"
{
    echo "Automatic sync of \`$UPSTREAM_NAME\` (\`${upstream:0:7}\`) into \`$FORK_BRANCH\` hit merge conflicts."
    echo
    if [[ ${#editable[@]} -gt 0 ]]; then
        echo "### Resolve these conflicts"
        printf -- '- `%s`\n' "${editable[@]}"
        echo
        echo "Click **Resolve conflicts** at the bottom of this page, pick the right code in each file, then **Mark as resolved** and **Commit merge**. That commits the merge to \`$sync_branch\`."
        echo
    else
        echo "Every conflict was in a file GitHub's editor can't handle, so the merge is already done on this branch. Review the changes, then merge."
        echo
    fi
    if [[ ${#fixed_deleted[@]} -gt 0 ]]; then
        echo "### Deleted on one side, changed on the other"
        echo "GitHub's editor can't resolve these, so the surviving version was kept. Check whether each should still exist:"
        printf -- '- `%s`\n' "${fixed_deleted[@]}"
        echo
    fi
    if [[ -n "${PR_NOTE:-}" ]]; then
        echo "$PR_NOTE"
        echo
    fi
    echo "### What happens next"
    if [[ ${#lockfiles[@]} -gt 0 ]]; then
        echo "- After each push here, the **Sync conflicts** check makes sure no conflict markers are left and regenerates $(printf '`%s`, ' "${lockfiles[@]}" | sed 's/, $//')."
    else
        echo "- After each push here, the **Sync conflicts** check makes sure no conflict markers are left."
    fi
    echo "- When the checks pass, merge with **Create a merge commit**. Squash or rebase drops the upstream history, and the next sync would conflict again."
} > "$body"

if [[ -z "$pr" ]]; then
    gh pr create --head "$sync_branch" --base "$FORK_BRANCH" --title "Resolve upstream sync conflicts" --body-file "$body"
else
    gh pr edit "$pr" --body-file "$body"
fi
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    cat "$body" >> "$GITHUB_STEP_SUMMARY"
fi
