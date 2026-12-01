import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/audio/automix_audio_engine.dart';
import 'package:lazer_nextgen/utils/media_requests.dart';
import 'package:lazer_nextgen/utils/system_http.dart';

const _loopback = '127.0.0.1';
const _cdn = 'audio-relay-fixture.invalid';
const _query = 'sig=a%2Bb%2Fc%3D&tag=2&tag=1&name=a+b%20c';
const _bytes = <int>[0, 16, 128, 255, 7, 10];
const _range = 'bytes=2-4';
const _contentRange = 'bytes 2-4/6';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (name, makeEngine) in <(String, AudioEngine Function())>[
    ('AutoMix', () => AutoMixAudioEngine()),
    ('JustAudio', () => JustAudioEngine()),
  ]) {
    test(
      '$name relays signed sources through the configured audio route',
      () async {
        final proxied = <HttpRequest>[];
        final direct = <HttpRequest>[];
        final proxy = await _serve(_cdn, proxied);
        final origin = await _serve(_loopback, direct);
        final network = _FixtureNetwork(origin.port);
        final previousMode = SystemHttpProxy.currentMode;
        final previousEndpoint = SystemHttpProxy.customEndpoint;
        final previousRules = SystemHttpProxy.cachedSystemRules;
        addTearDown(
          () => SystemHttpProxy.setMode(
            previousMode,
            endpoint: previousEndpoint,
            initialSystemRules: previousRules,
          ),
        );
        SystemHttpProxy.setMode(
          ProxyMode.custom,
          endpoint: 'http://$_loopback:${proxy.port}',
        );

        await HttpOverrides.runWithHttpOverrides(() async {
          // MPV only sees the relay; its own client never uses the app's proxy.
          final decoder = HttpClient()
            ..userAgent = 'fixture-mpv/1'
            ..findProxy = (_) => 'DIRECT';
          addTearDown(() => decoder.close(force: true));
          late Uri source;
          final previousPlatform = JustAudioPlatform.instance;
          addTearDown(() => JustAudioPlatform.instance = previousPlatform);
          JustAudioPlatform.instance = _MpvPlatform((relay) async {
            expect(relay.scheme, 'http');
            expect(relay.host, _loopback);
            expect(relay.authority, isNot(source.authority));
            expect(relay.path, '/videoplayback');
            expect(relay.query, source.query);
            await _readAudio(decoder, relay);
          });
          final engine = makeEngine();
          addTearDown(() async {
            try {
              // Release the active platform before restoring its singleton.
              await engine.stop();
            } finally {
              engine.dispose();
            }
          });

          for (final (url, provider, received) in [
            ('http://$_cdn/videoplayback?$_query', 'external', proxied),
            (
              'http://$_loopback:${origin.port}/videoplayback?$_query&local=1',
              'local',
              direct,
            ),
          ]) {
            source = Uri.parse(url);
            final ua = 'provider-$provider/1';
            final site = 'https://$provider.provider.invalid';
            final previousHeaders = MediaRequestRules.headers(url);
            addTearDown(
              () => MediaRequestRules.rememberStream(url, previousHeaders),
            );
            MediaRequestRules.rememberStream(url, {
              'user-agent': ua,
              'Origin': site,
              'Referer': '$site/watch',
              'Range': 'bytes=0-', // Provider hint, not the decoder's seek.
            });
            await engine.setUrl(url);

            expect(received, hasLength(2));
            final target = provider == 'external'
                ? url
                : url.substring(source.origin.length);
            for (final request in received) {
              // Forward proxies receive an absolute URI; local origins get origin-form.
              expect(request.uri.toString(), target);
              expect(request.headers.value(HttpHeaders.userAgentHeader), ua);
              expect(request.headers.value('origin'), site);
              expect(
                request.headers.value(HttpHeaders.refererHeader),
                '$site/watch',
              );
            }
            expect(
              received.map((r) => r.headers.value(HttpHeaders.rangeHeader)),
              [_range, null],
            );
          }
          expect(
            proxied,
            hasLength(2),
            reason: 'the local origin must bypass the proxy',
          );
          // The relay must keep the outer override's socket factory on both hops.
          expect(network.dials, containsAll([proxy.port, origin.port]));
        }, network);
      },
    );
  }
}

Future<HttpServer> _serve(String host, List<HttpRequest> received) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    received.add(request);
    final response = request.response..persistentConnection = false;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (request.requestedUri.host != host) {
      response.statusCode = HttpStatus.forbidden;
    } else if (range != null && range != _range) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
    } else {
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, _contentRange);
      }
      final body = range == null ? _bytes : _bytes.sublist(2, 5);
      response.contentLength = body.length;
      response.add(body);
    }
    await response.close();
  });
  return server;
}

Future<void> _readAudio(HttpClient decoder, Uri relay) async {
  for (final range in <String?>[_range, null]) {
    final request = await decoder.getUrl(relay);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final bytes = await response.expand((chunk) => chunk).toList();
    expect(
      response.statusCode,
      range == null ? HttpStatus.ok : HttpStatus.partialContent,
    );
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      range == null ? null : _contentRange,
    );
    expect(bytes, range == null ? _bytes : _bytes.sublist(2, 5));
  }
}

// Replace flutter_test's canned HTTP client only in the fixture zone. Unfixed
// default egress gets a local 403, never a DNS lookup or an external connection.
class _FixtureNetwork extends HttpOverrides {
  _FixtureNetwork(this.deniedPort);
  final int deniedPort;
  final dials = <int>{};

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (uri) =>
        uri.host == _loopback ? 'DIRECT' : 'PROXY $_loopback:$deniedPort';
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      final port = (proxyHost ?? uri.host) == _loopback
          ? (proxyPort ?? uri.port)
          : deniedPort;
      dials.add(port);
      return Socket.startConnect(InternetAddress.loopbackIPv4, port);
    };
    return client;
  }
}

class _MpvPlatform extends JustAudioPlatform {
  _MpvPlatform(this.read);
  final Future<void> Function(Uri) read;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _MpvPlayer(request.id, read);
}

class _MpvPlayer extends AudioPlayerPlatform {
  _MpvPlayer(super.id, this.read);
  final Future<void> Function(Uri) read;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final source = request.audioSourceMessage as UriAudioSourceMessage;
    await read(Uri.parse(source.uri));
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: Duration.zero,
        bufferedPosition: Duration.zero,
        duration: null,
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
    return LoadResponse(duration: null);
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();
  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await _events.close();
    return DisposeResponse();
  }
}
