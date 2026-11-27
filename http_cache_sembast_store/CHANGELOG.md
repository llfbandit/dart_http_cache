## 1.0.2
- fix: `deleteFromPath` skipped entries when more than 10 were stored.
- fix: Store can be used again after `close`.
- fix: Recover from a failed database open instead of failing every later call.
- fix: `getFromPath` no longer misses or repeats entries during concurrent writes.

## 1.0.1
- fix: don't misreport older store unknown status code entry as 304.
- fix: Store race condition when cleaning at start.
- chore: Min SDK is now 3.8.0.

## 1.0.0
- feat: Saves response status code.
- chore: Updated dependencies.

## 0.2.0
- chore: Updated dependencies.

## 0.1.0

* chore: Initial release.
