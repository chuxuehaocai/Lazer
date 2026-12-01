/// Routes GitHub *download* traffic through `gh-proxy.com`.
///
/// The release API answers a small JSON document and is reached directly
/// (through the system proxy when one is configured). Release archives are tens
/// of megabytes served by `github.com`'s asset CDN, which is routinely too slow
/// or unreachable from mainland China, so those requests can be rewritten to
/// `https://gh-proxy.com/<original>`.
///
/// The rewrite is deliberately limited to hosts `gh-proxy.com` actually
/// mirrors. `api.github.com` is not one of them: wrapping it would turn a
/// working check into a broken one, so [apply] leaves every other host alone.
abstract final class GhProxy {
  /// The public mirror. `gh-proxy.com` streams the original response through,
  /// including redirects, so the usual HTTP client settings still apply.
  static const String prefix = 'https://gh-proxy.com/';

  static const String host = 'gh-proxy.com';

  /// Hosts the mirror accepts. Everything else keeps its direct URL.
  static const Set<String> proxiedHosts = <String>{
    'github.com',
    'objects.githubusercontent.com',
    'raw.githubusercontent.com',
    'gist.githubusercontent.com',
    'gist.github.com',
  };

  /// Whether [url] is already wrapped in the mirror prefix.
  static bool isProxied(Uri url) =>
      url.scheme == 'https' && url.host == host && url.path.length > 1;

  /// Removes one mirror prefix, or returns null when [url] is not wrapped.
  ///
  /// The wrapped text is a full URL, so it has to be parsed back rather than
  /// string-sliced: `https://gh-proxy.com/https://github.com/a/b` carries a
  /// second scheme after the first slash.
  static Uri? unwrap(Uri url) {
    if (!isProxied(url)) return null;
    final String inner = url.toString().substring(prefix.length);
    final Uri? target = Uri.tryParse(inner);
    if (target == null || !target.hasScheme || target.host.isEmpty) return null;
    return target;
  }

  /// The URL to actually request for [url].
  ///
  /// With [enabled], a GitHub download host is wrapped once (a second call is a
  /// no-op). Without it, an already wrapped URL is unwrapped so a user turning
  /// the mirror off goes back to the origin instead of keeping stale state.
  static Uri apply(Uri url, {required bool enabled}) {
    if (!enabled) return unwrap(url) ?? url;
    if (isProxied(url)) return url;
    if (url.scheme != 'https') return url;
    if (!proxiedHosts.contains(url.host.toLowerCase())) return url;
    return Uri.parse('$prefix$url');
  }
}
