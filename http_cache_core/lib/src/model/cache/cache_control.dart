import 'package:collection/collection.dart';
import 'package:http_cache_core/src/model/utils/contants.dart';
import 'package:string_scanner/string_scanner.dart';

final _knownAttributes = RegExp(
  r'^(max-age|max-stale|min-fresh|must-revalidate|public|private|no-cache|no-store)$',
  caseSensitive: false,
);
final _quotedString = RegExp(r'"(?:[^"\\]|\\.)*"');
final _quotedPair = RegExp(r'\\(.)');

const _maxAgeHeader = 'max-age';
const _maxStaleHeader = 'max-stale';
// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.1.2: bare max-stale (no delta-seconds) means accept any stale age.
const _maxStaleUnlimited = 315360000; // 10 years in seconds
const _minFreshHeader = 'min-fresh';
const _mustRevalidateHeader = 'must-revalidate';
const _privateHeader = 'private';
const _publicHeader = 'public';
const _noCacheHeader = 'no-cache';
const _noStoreHeader = 'no-store';

/// Cache-Control header subset representation
class CacheControl {
  /// The duration past the response's served date that it can be served without validation. (in seconds).
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.2.8
  final int maxAge;

  /// 'public' / 'private'.
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.2.5
  final String? privacy;

  /// In a response, this field's name "no-cache" is misleading. It doesn't prevent from caching
  /// the response; it only means we have to validate the response with the origin server.
  ///
  /// In a request, it means do not use a cache to satisfy the request.
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.2.2
  final bool noCache;

  /// Disallow to store the response into cache.
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.2.3
  final bool noStore;

  /// The "max-stale" request directive indicates that the client is
  /// willing to accept a response that has exceeded its freshness
  /// lifetime.
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.1.2
  final int maxStale;

  /// The "min-fresh" request directive indicates that the client is
  /// willing to accept a response whose freshness lifetime is no less than
  /// its current age.
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.1.3
  final int minFresh;

  /// The "must-revalidate" response directive indicates that once it has
  /// become stale, a cache MUST NOT use the response to satisfy subsequent
  /// requests without successful validation on the origin server.
  ///
  /// https://datatracker.ietf.org/doc/html/rfc7234#section-5.2.2.1
  final bool mustRevalidate;

  /// Other attributes not parsed
  final List<String> other;

  CacheControl({
    this.maxAge = -1,
    this.privacy,
    this.maxStale = -1,
    this.minFresh = -1,
    this.mustRevalidate = false,
    this.noCache = false,
    this.noStore = false,
    this.other = const [],
  });

  /// Builds Cache Control from header values
  factory CacheControl.fromString(String? headerValues) {
    return CacheControl.fromHeader(
      headerValues != null ? [headerValues] : null,
    );
  }

  /// Builds Cache Control from header values
  factory CacheControl.fromHeader(List<String>? headerValues) {
    // Parses single header value
    void parseHeaderValue(
      StringScanner scanner,
      Map<String, String> parameters,
      List<String> other,
    ) {
      scanner.scan(whitespace);
      if (scanner.isDone) return;

      try {
        scanner.expect(token);

        final attribute = scanner.lastMatch![0]!;

        if (_knownAttributes.hasMatch(attribute)) {
          final name = attribute.toLowerCase();
          if (scanner.scan('=')) {
            if (scanner.scan(_quotedString)) {
              final quoted = scanner.lastMatch![0]!;
              parameters[name] = quoted
                  .substring(1, quoted.length - 1)
                  .replaceAllMapped(_quotedPair, (m) => m[1]!);
            } else {
              scanner.expect(token);
              parameters[name] = scanner.lastMatch![0]!;
            }
          } else {
            parameters[name] = name;
          }
        } else {
          if (scanner.scan('=')) {
            if (!scanner.scan(_quotedString)) scanner.expect(token);
            other.add('$attribute=${scanner.lastMatch![0]!}');
          } else {
            other.add(attribute);
          }
        }
        scanner.scan(whitespace);
      } on FormatException {
        // Non-token character (e.g. '{', '}') — skip this directive.
        scanner.scan(RegExp(r'[^,]*'));
      }
    }

    headerValues ??= [];

    final parameters = <String, String>{};
    final other = <String>[];

    for (var value in headerValues) {
      if (value.isNotEmpty) {
        final scanner = StringScanner(value);
        while (!scanner.isDone) {
          parseHeaderValue(scanner, parameters, other);

          // Consume the separator, so malformed input never throw.
          if (!scanner.scan(',')) {
            scanner.scan(RegExp(r'[^,]*'));
            scanner.scan(',');
          }
        }
      }
    }

    return CacheControl(
      maxAge: int.tryParse(parameters[_maxAgeHeader] ?? '') ?? -1,
      // A bare max-stale stores its own name; an invalid value is ignored.
      maxStale: parameters[_maxStaleHeader] == _maxStaleHeader
          ? _maxStaleUnlimited
          : int.tryParse(parameters[_maxStaleHeader] ?? '') ?? -1,
      minFresh: int.tryParse(parameters[_minFreshHeader] ?? '') ?? -1,
      mustRevalidate: parameters.containsKey(_mustRevalidateHeader),
      // The more restrictive private wins over public.
      privacy: parameters.containsKey(_privateHeader)
          ? _privateHeader
          : parameters.containsKey(_publicHeader)
          ? _publicHeader
          : null,
      noCache: parameters.containsKey(_noCacheHeader),
      noStore: parameters.containsKey(_noStoreHeader),
      other: other,
    );
  }

  /// Serialize cache-control values
  String toHeader() {
    final header = <String>[];

    if (maxAge != -1) header.add('$_maxAgeHeader=$maxAge');
    if (maxStale == _maxStaleUnlimited) {
      header.add(_maxStaleHeader);
    } else if (maxStale != -1) {
      header.add('$_maxStaleHeader=$maxStale');
    }
    if (minFresh != -1) header.add('$_minFreshHeader=$minFresh');
    if (mustRevalidate) header.add(_mustRevalidateHeader);
    if (privacy != null) header.add(privacy!);
    if (noCache) header.add(_noCacheHeader);
    if (noStore) header.add(_noStoreHeader);
    if (other.isNotEmpty) header.addAll(other);

    return header.join(', ');
  }

  static const _eq = DeepCollectionEquality();

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;

    return other is CacheControl &&
        other.maxAge == maxAge &&
        other.privacy == privacy &&
        other.noCache == noCache &&
        other.noStore == noStore &&
        other.maxStale == maxStale &&
        other.minFresh == minFresh &&
        other.mustRevalidate == mustRevalidate &&
        _eq.equals(other.other, this.other);
  }

  @override
  int get hashCode {
    return maxAge.hashCode ^
        privacy.hashCode ^
        noCache.hashCode ^
        noStore.hashCode ^
        maxStale.hashCode ^
        minFresh.hashCode ^
        mustRevalidate.hashCode ^
        Object.hashAll(other);
  }
}
