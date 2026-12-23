# Crucial Rollback Runbook

Steps to revert a bad Crucial release, macOS app update, or cleanup action without data loss.

## 1. Roll Back a Cleanup Action (End Users)

Crucial never runs irreversible `rm -rf` deletions. Every removed item moves via `FileManager.trashItem` or `NSWorkspace.shared.recycle`:

1. Open **Trash** from the Dock or via **Crucial Settings -> Open Trash in Finder**.
2. Right-click the moved item and choose **Put Back**.
3. If an application bundle was uninstalled, return the `.app` to `/Applications` or `~/Applications` and restore its `~/Library/` folders.

## 2. Roll Back a GitHub Release DMG

If a newly published DMG causes a regression or fails signature verification:

1. Download the previous known-good release asset (or rebuild from the previous git tag):
   ```bash
   git fetch --tags
   git checkout <previous-good-tag>
   ./scripts/build_app.sh
   ./scripts/package_dmg.sh
   ```
2. Run verification before publishing:
   ```bash
   bash scripts/smoke_test.sh --app build/Crucial.app
   ```
3. Mark the broken GitHub Release as a pre-release or replace its DMG asset, and post a short note in the release body.

## 3. Roll Back Source Changes on `main`

1. Revert the offending merge commit via a pull request (never force-push `main`):
   ```bash
   git checkout -b revert/<short-reason>
   git revert -m 1 <merge-commit-sha>
   git push -u origin revert/<short-reason>
   ```
2. Open a pull request, wait for `ci.yml` (`build-and-test` and `smoke_test.sh`), then merge.

## 4. Reset Local Crucial Preferences

To remove local Crucial state without touching personal files:

```bash
defaults delete com.crucial.cleaner
rm -rf "$HOME/Library/Application Support/Crucial"
```
