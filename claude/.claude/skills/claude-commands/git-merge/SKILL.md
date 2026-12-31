---
name: git-merge
description: Merge the open PR associated with the current branch if all checks have passed, then sync to main.
category: git
---

Merge the open PR associated with the current branch if all checks have passed, then sync to main.

1. Get the current branch: `git branch --show-current`
   If it is the default branch (main/master), stop and report there is nothing to merge.

2. Find an open PR for this branch:
   `gh pr list --head <branch> --state open --json number,title,url,mergeable,mergeStateStatus,statusCheckRollup`
   If no open PR exists, stop and report that no open PR was found for this branch.

3. Report the PR number, title, and URL.

4. Check mergeability:
   - `mergeable` must be `MERGEABLE` (not `CONFLICTING` or `UNKNOWN`)
   - `mergeStateStatus` must be `CLEAN` (not `BLOCKED`, `DIRTY`, or `UNSTABLE`)
   - All entries in `statusCheckRollup` must have `status: COMPLETED` and `conclusion: SUCCESS` (skip neutral conclusions)
   If any check is still running (QUEUED or IN_PROGRESS), stop and report which checks are pending.
   If any check failed, stop and report which checks failed.
   If there are merge conflicts, stop and report that the branch has conflicts with the base.

5. If all checks pass and the branch is mergeable, confirm who `gh` is acting as: `gh auth status --active`.
   It must be `sbates130272` for personal repos; with `GITHUB_TOKEN` set this is already the case.
   Do not use `gh auth switch` — it has no effect while `GITHUB_TOKEN` is set. If the repo belongs
   to an AMD or ROCm org that the personal account cannot merge into, prefix the commands below
   with `GH_TOKEN="$GH_TOKEN_STEBATES_AMDENG"` instead.
   Check which merge methods the repo allows:
   `gh repo view --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed`
   Use `--merge` if merge commits are allowed, otherwise `--squash`, otherwise `--rebase`.
   Then merge and delete the branch, and report which method was used:
   `gh pr merge <number> --<method> --delete-branch`

6. Report the merge outcome.

7. Run the git-main skill to sync the local repo to main and clean up stale branches.
