/// Addresses a gateway hands out for one playback session.
///
/// A provider plugin may serve audio through its own loopback HTTP server (a
/// `…:port/videoplayback` style proxy). Such an address belongs to the plugin
/// process that minted it: the port and whatever token sits in the path are
/// created when the plugin starts and are gone the moment it is disabled,
/// restarted or reloaded. Treating it like a CDN link — remembering it for a
/// recovery reload, or handing it to the engine as the successor of the current
/// song — is what produced
/// `Failed to open http://127.0.0.1:52741/videoplayback` right after start-up:
/// the persisted queue was reopened through an address minted by a session that
/// no longer existed.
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
