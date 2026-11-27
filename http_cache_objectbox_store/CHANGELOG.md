## 2.2.0
- feat: Update objectbox to ^6.0.0-rc.1. So we're compatible with the upcoming 6.0.0 stable release.
- fix: Don't misreport older store unknown status code entry as 304.
- fix: `deleteFromPath` skipped entries when more than 10 were stored.
- fix: Persist `max-stale`, `min-fresh` and `must-revalidate` Cache-Control directives.
- fix: Concurrent `set` calls on the same key could store duplicate entries.
- fix: Cache-Control entries were never deleted with their response (existing orphans are purged on `clean`).
- fix: Store can be used again after `close`.
- perf: `clean(staleOnly: true)` filters stale entries in DB instead of loading the whole cache.

## 2.1.0
- chore: Min SDK is now 3.8.0.
- feat: Update objectbox to ^5.0.0.
- fix: Generate objectbox-model.json and objectbox.g.dart to src directory.

## 2.0.1
- fix: save bytes array as unsigned bytes

## 2.0.0
- feat: Saves response status code.
- chore: Updated dependencies.

## 1.1.3
- chore: Updated dependencies.

## 1.1.2
- chore: Updated dependencies.

## 1.1.1
- chore: Updated dependencies.

## 1.1.0
- feat: Add `Store.getFromPath` method.
- feat: Add `Store.deleteFromPath` method.

## 1.0.1
- Update ObjectBox package.

## 1.0.0
- Add request date to stored values.
- Raise dio_cache_interceptor minimum version.

## 0.0.2
- core: Updated dependencies.


## 0.0.1
- Initial release
