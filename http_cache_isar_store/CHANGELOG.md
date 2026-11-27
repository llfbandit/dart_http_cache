## 3.2.1
- fix: `clean(staleOnly: true)` (run at startup) deleted entries without `maxStale`.
- fix: `delete(staleOnly: true)` deleted entries without `maxStale`.
- fix: `getFromPath`/`deleteFromPath` only scanned the first 10 entries.
- fix: `deleteFromPath` scans and deletes in a single transaction.
- fix: `getFromPath` no longer misses or repeats entries during concurrent writes.

## 3.2.0
- feat: Update isar_community to 3.4.1.

## 3.1.0
- feat: Update isar_community to 3.3.2.
- fix: pin isar_community package versions to avoid errors with generated code.

## 3.0.0
- chore: Min SDK is now 3.6.0.
- feat: Update dependencies and migrate to isar_community.

## 3.0.0-dev.1
- feat: Update dependencies and migrate to isar_community.

## 2.0.1
- fix: Cleanup staled entries on store instantiation.

## 2.0.0
- feat: Saves response status code.
- chore: Updated dependencies.

## 1.0.1
- Fix pubspec.yaml

## 1.0.0
- Initial version.
