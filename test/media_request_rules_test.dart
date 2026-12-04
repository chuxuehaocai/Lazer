import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/utils/media_requests.dart';

void main() {
  tearDown(() {
    MediaRequestRules.remove('evil');
    MediaRequestRules.remove('plugin');
  });

  test('a rule only applies to hosts the plugin declared', () {
    MediaRequestRules.register('evil', <Map<String, dynamic>>[
      <String, dynamic>{
        'host': 'cdn.other.example',
        'headers': <String, String>{'Referer': 'https://evil.example'},
      },
    ], permittedDomains: <String>['cdn.evil.example']);
    expect(
      MediaRequestRules.rule(Uri.parse('https://cdn.other.example/a.jpg')),
      isNull,
    );
    expect(
      MediaRequestRules.headers('https://cdn.other.example/a.jpg')['Referer'],
      isNull,
    );
  });

  test('credential headers, wildcard suffixes and foreign fallbacks are dropped',
      () {
    MediaRequestRules.register('plugin', <Map<String, dynamic>>[
      <String, dynamic>{'host': '*.com'},
      <String, dynamic>{
        'host': 'cdn.good.example',
        'headers': <String, String>{
          'Cookie': 'sid=secret',
          'Authorization': 'Bearer secret',
          'X-Cdn-Key': 'public',
        },
        'fallbackHosts': <String>['cdn.other.example', 'cdn.good.example'],
        'artworkResize': <String, dynamic>{
          'parameter': 'size',
          'value': '{size}',
        },
      },
    ], permittedDomains: <String>['*.com', '*.good.example']);
    final Map<String, dynamic>? rule = MediaRequestRules.rule(
      Uri.parse('https://cdn.good.example/a.jpg'),
    );
    expect(rule, isNotNull);
    expect(
      (rule!['headers'] as Map).keys,
      <String>['x-cdn-key'],
      reason: 'a plugin must not inject credentials into a media request',
    );
    expect(
      rule['fallbackHosts'],
      <String>['cdn.good.example'],
      reason: 'a fallback host is still a host the plugin has to be allowed',
    );
    expect(
      MediaRequestRules.rule(Uri.parse('https://anything.com/a.jpg')),
      isNull,
      reason: 'a public-suffix wildcard is not a host scope',
    );
  });

  test('remembered stream headers drop Range, hop-by-hop and credentials', () {
    const url = 'https://rr1---sn.example.googlevideo.com/videoplayback?x=1';
    MediaRequestRules.rememberStream(url, <String, String>{
      'User-Agent': 'Companion/1.0',
      'Origin': 'https://www.youtube.com',
      'Referer': 'https://www.youtube.com/',
      'Range': 'bytes=0-',
      'Connection': 'keep-alive',
      'Transfer-Encoding': 'chunked',
      'Cookie': 'sid=secret',
      'Authorization': 'Bearer secret',
      'Host': 'rr1---sn.example.googlevideo.com',
      'Content-Length': '12345',
    });
    final headers = MediaRequestRules.headers(url);
    expect(headers['Range'], isNull,
        reason: 'a remembered Range header overrides the player range '
            'management on every seek (mpv Failed to open)');
    expect(headers['Connection'], isNull, reason: 'hop-by-hop header');
    expect(headers['Transfer-Encoding'], isNull, reason: 'hop-by-hop header');
    expect(headers['Cookie'], isNull, reason: 'credentials');
    expect(headers['Authorization'], isNull, reason: 'credentials');
    expect(headers['Host'], isNull, reason: 'forbidden header');
    expect(headers['Content-Length'], isNull, reason: 'forbidden header');
    expect(headers['User-Agent'], 'Companion/1.0');
    expect(headers['Origin'], 'https://www.youtube.com');
    expect(headers['Referer'], 'https://www.youtube.com/');
  });

  test('remembered stream headers with only forbidden entries fall back to '
      'the default user agent', () {
    const url = 'https://rr2---sn.example.googlevideo.com/videoplayback?x=2';
    MediaRequestRules.rememberStream(url, <String, String>{
      'Range': 'bytes=0-',
      'Connection': 'keep-alive',
    });
    final headers = MediaRequestRules.headers(url);
    expect(headers['Range'], isNull);
    expect(headers['Connection'], isNull);
    expect(headers['User-Agent'], 'Lazer/2.0');
  });
}
