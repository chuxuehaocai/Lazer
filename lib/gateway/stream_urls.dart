/// Addresses a gateway hands out for one playback session.
///
/// A provider's own loopback URL is valid only while its server is running.
/// Check the URL returned by the gateway, not the one in an MPV error:
/// just_audio also rewrites remote streams to loopback to forward HTTP headers.
/// The persisted queue stores track IDs and metadata, not these stream URLs.
library;

/// Whether [url] points at a loopback HTTP server.
///
/// Local files (`file:`), assets and ordinary HTTP(S) sources answer false and
/// keep their existing handling. The app's own stream gate is loopback too, but
/// it lives for the whole launch and its token stays valid, so callers that care
/// about the difference ask whether the *plugin* that answers for the track is
/// still the same one rather than relying on this alone.
bool isLoopbackStreamUrl(String url) {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final String host = uri.host.toLowerCase();
  if (host.isEmpty) return false;
  return host == 'localhost' ||
      host == '::1' ||
      host == '0.0.0.0' ||
      host.startsWith('127.') ||
      host.endsWith('.localhost');
}
