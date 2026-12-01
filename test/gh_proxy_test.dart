import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/updates/gh_proxy.dart';

void main() {
  final Uri asset = Uri.parse(
    'https://github.com/chuxuehaocai/Lazer/releases/download/v2.1.0/'
    'Lazer-v2.1.0-Windows-x86_64.zip',
  );

  test('wraps a release download in the mirror when enabled', () {
    final Uri routed = GhProxy.apply(asset, enabled: true);
    expect(routed.host, GhProxy.host);
    expect(routed.toString(), '${GhProxy.prefix}$asset');
    expect(GhProxy.isProxied(routed), isTrue);
  });

  test('leaves the release API and other hosts alone', () {
    final Uri api = Uri.parse(
      'https://api.github.com/repos/chuxuehaocai/Lazer/releases?per_page=100',
    );
    expect(GhProxy.apply(api, enabled: true), api);
    final Uri other = Uri.parse('https://example.com/Lazer.zip');
    expect(GhProxy.apply(other, enabled: true), other);
  });

  test('wrapping twice is a no-op', () {
    final Uri routed = GhProxy.apply(asset, enabled: true);
    expect(GhProxy.apply(routed, enabled: true), routed);
  });

  test('disabling the mirror unwraps back to the origin', () {
    final Uri routed = GhProxy.apply(asset, enabled: true);
    expect(GhProxy.apply(routed, enabled: false), asset);
  });

  test('unwrap refuses a wrapped value that is not a URL', () {
    expect(GhProxy.unwrap(Uri.parse('https://gh-proxy.com/not-a-url')), isNull);
    expect(GhProxy.unwrap(asset), isNull);
  });

  test('an http origin is never wrapped', () {
    final Uri insecure = Uri.parse('http://github.com/a/b.zip');
    expect(GhProxy.apply(insecure, enabled: true), insecure);
  });
}
