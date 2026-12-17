# Git workflow

Every change reaches `main` through a branch and a pull request. Claude writes
the change; the human reviews it before it merges.

**Use plain branches, not worktrees.** This differs from the brainframe repo.

1. Start from an up-to-date `main`, on a short kebab-case branch:

   ```bash
   git switch main && git pull
   git switch -c <slug>
   ```

2. When the work is done, and before committing, offer a local review in
   [difit](https://github.com/yoshiko-pg/difit) if it is installed. Mark new
   files by name with `git add -N`; do not use `--include-untracked`.
3. Before committing, make these pass:

   ```bash
   dart format lib test tool example
   dart analyze --fatal-infos
   markdownlint-cli2
   ```

   For changes under `brainframe_sync_flutter/`, also run there:

   ```bash
   dart format lib test example/lib
   flutter analyze
   ```

4. Push the branch and open a pull request. The pre-push hook runs the tests
   and the 90% coverage check, for the plugin too when it changed. CI also
   builds the example app for Android and, on a Mac, for iOS. Do not merge
   before the human approves.
5. Squash-merge, then return to `main` and pull:

   ```bash
   gh pr merge --squash --delete-branch
   git switch main && git pull
   ```
