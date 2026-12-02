import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../audio/audio_engine.dart';
import '../plugins/plugin_extensions.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/plugin_runtime.dart';
import '../state/app_state.dart';
import 'plugin_canvas_worker.dart'
    if (dart.library.js_interop) 'plugin_canvas_worker_web.dart';

/// A foreground surface for a plugin-owned view. Only bounded data crosses the
/// worker boundary. The plugin defines its controls, coordinates and behavior.
class PluginCanvasPage extends StatefulWidget {
  const PluginCanvasPage({
    super.key,
    required this.state,
    required this.plugin,
    required this.page,
  });
  final AppState state;
  final InstalledPlugin plugin;
  final LuaPluginPage page;
  @override
  State<PluginCanvasPage> createState() => _PluginCanvasState();
}

class _PluginCanvasState extends State<PluginCanvasPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final worker = PluginCanvasWorker(
    widget.state.pluginManager,
    widget.plugin,
  );
  late final PluginRuntime? runtime = widget.plugin.runtime;
  late final Widget workerView = worker.view;
  late final Ticker ticker;
  final clock = Stopwatch()..start();
  final input = <List<Object>>[];
  final focus = FocusNode();
  AppState get player => widget.state;
  int generation = 0;
  bool busy = false;
  String? queuedAction;
  String? trackId, pickedText, error;
  Map view = const {};
  bool get mobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  bool current(int epoch) =>
      mounted &&
      generation == epoch &&
      widget.plugin.enabled &&
      runtime != null &&
      identical(widget.plugin.runtime, runtime) &&
      widget.state.pluginManager.plugins.contains(widget.plugin);
  @override
  void initState() {
    super.initState();
    ticker = createTicker((_) {
      if (!busy && view['animate'] == true) unawaited(_event('frame'));
    });
    WidgetsBinding.instance.addObserver(this);
    player.addListener(_trackChanged);
    if (mobile && !kIsWeb && widget.page.landscape) {
      unawaited(
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
    }
    trackId = player.current?.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_event('open'));
    });
  }

  void _trackChanged() {
    if (trackId == player.current?.id) return;
    trackId = player.current?.id;
    pickedText = null;
    queuedAction = null;
    generation++;
    input.clear();
    unawaited(_event('track'));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !busy && view['animate'] == true) {
      unawaited(_event('background'));
    }
  }

  @override
  void dispose() {
    generation++;
    ticker.dispose();
    focus.dispose();
    player.removeListener(_trackChanged);
    WidgetsBinding.instance.removeObserver(this);
    worker.close();
    if (mobile && !kIsWeb && widget.page.landscape) {
      unawaited(SystemChrome.setPreferredOrientations([]));
    }
    super.dispose();
  }

  Future<void> _event(String event, {String? action}) async {
    final epoch = generation;
    if (!current(epoch)) return;
    busy = true;
    final track = player.current;
    final inputs = List.of(input);
    input.clear();
    Map<String, dynamic> data = {
      'event': event,
      'action': ?action,
      'inputs': inputs,
      if (event == 'open' || event == 'track')
        'track': track == null
            ? null
            : {
                'title': track.title,
                'artist': track.artist,
                'duration': track.duration.inMilliseconds,
                'seed': track.coverSeed,
              },
    };
    try {
      for (int step = 0; step < 24; step++) {
        final result = await worker.invoke('page_event', {
          ...data,
          'page': widget.page.id,
          'position': player.precisePosition.inMilliseconds,
          'time': clock.elapsedMilliseconds,
          'playing': player.playing,
          'buffering': player.buffering,
        });
        if (!current(epoch)) return;
        if (result is! Map || result['error'] != null) {
          throw FormatException(
            result is Map ? result['error'].toString() : 'Invalid plugin view',
          );
        }
        if (result['view'] case final Map next) {
          setState(() {
            view = next;
            error = null;
          });
          if (next['animate'] == true && !ticker.isActive) {
            focus.requestFocus();
            ticker.start();
          }
          if (next['animate'] != true && ticker.isActive) ticker.stop();
        }
        final request = result['request'];
        if (request == null) return;
        if (request is! Map) {
          throw const FormatException('Invalid page request');
        }
        data = {'event': 'reply', 'tag': request['tag']};
        try {
          data['value'] = await _request(
            request,
            epoch,
            fromAction: action != null,
          );
        } catch (e) {
          data['error'] = e.toString();
        }
        if (!current(epoch)) return;
      }
      throw const FormatException('Too many page requests');
    } catch (e) {
      if (current(epoch)) {
        ticker.stop();
        setState(() => error = e.toString());
      }
    } finally {
      if (current(epoch)) {
        busy = false;
        final next = queuedAction;
        queuedAction = null;
        if (next != null) unawaited(_event('action', action: next));
      }
    }
  }

  Future<void> _chunk(String kind, Object data, int epoch) async {
    if (!current(epoch)) return;
    final reply = await worker.invoke('page_chunk', {
      'page': widget.page.id,
      'kind': kind,
      'data': data,
    });
    if (reply is Map && reply['error'] != null) {
      throw FormatException(reply['error'].toString());
    }
  }

  Future<bool> _text(String? text, int epoch) async {
    if (text == null) return false;
    if (utf8.encode(text).length > 512 * 1024) {
      throw const FormatException('Text exceeds 512 KiB');
    }
    for (var i = 0; i < text.length && current(epoch);) {
      var end = math.min(i + 12000, text.length);
      if (end < text.length && (text.codeUnitAt(end - 1) & 0xfc00) == 0xd800) {
        end--;
      }
      await _chunk('text', text.substring(i, end), epoch);
      i = end;
    }
    return true;
  }

  Future<Object?> _request(Map r, int epoch, {required bool fromAction}) async {
    switch (r['op']) {
      case 'playback':
        if (r['playing'] == false) player.pause();
        if (r['seek'] case final int pos) {
          await player.seekTo(Duration(milliseconds: math.max(0, pos)));
        }
        if (current(epoch) && r['playing'] == true) player.play();
        return null;
      case 'lyrics':
        await player.ensureCurrentLyrics();
        if (!current(epoch)) return null;
        var batch = <Map<String, Object>>[], bytes = 0;
        for (final line in player.lyrics) {
          final row = {
            'text': line.text,
            'time': line.time.inMilliseconds,
            'words': [
              for (final w in line.words)
                [w.start.inMilliseconds, w.duration.inMilliseconds, w.text],
            ],
          };
          final n = utf8.encode(jsonEncode(row)).length;
          if (n > 190000) throw const FormatException('Lyric line too large');
          if (bytes + n > 24000 && batch.isNotEmpty) {
            await _chunk('lyrics', batch, epoch);
            if (!current(epoch)) return null;
            batch = [];
            bytes = 0;
          }
          batch.add(row);
          bytes += n;
        }
        if (batch.isNotEmpty) await _chunk('lyrics', batch, epoch);
        return null;
      case 'audioLevels':
        return _audioLevels(epoch, r['duration']);
      case 'pickText':
        pickedText = null;
        final ext = r['extension'];
        if (!fromAction ||
            ext is! String ||
            !RegExp(r'^[a-z0-9]{1,10}$').hasMatch(ext)) {
          throw const FormatException('Invalid file selection');
        }
        final file = await openFile(
          acceptedTypeGroups: [
            XTypeGroup(
              label: ext.toUpperCase(),
              extensions: [ext],
              mimeTypes: ['text/plain', 'application/octet-stream'],
              uniformTypeIdentifiers: ['public.data'],
            ),
          ],
        );
        if (file == null || !current(epoch)) return false;
        if (await file.length() > 512 * 1024) {
          throw const FormatException('File exceeds 512 KiB');
        }
        final text = utf8.decode(await file.readAsBytes());
        if (!current(epoch)) return false;
        pickedText = text;
        return _text(text, epoch);
      case 'read':
      case 'write':
      case 'remove':
        if (!widget.plugin.manifest.storage) {
          throw const FormatException('Storage permission required');
        }
        final namespace = r['namespace'] ?? 'page';
        if (namespace is! String ||
            !RegExp(r'^[a-zA-Z0-9_-]{1,32}$').hasMatch(namespace)) {
          throw const FormatException('Invalid namespace');
        }
        final key = r['perTrack'] == true && trackId != null
            ? sha256.convert(utf8.encode(trackId!)).toString()
            : r['key'];
        if (key is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(key)) {
          throw const FormatException('Invalid storage key');
        }
        final path = [namespace, widget.plugin.manifest.id, key].join('.');
        final prefs = await SharedPreferences.getInstance();
        if (!current(epoch)) return null;
        if (r['op'] == 'remove') return prefs.remove(path);
        if (r['op'] == 'read') {
          final value = prefs.get(path);
          if (r['streamText'] == true) return _text(value as String?, epoch);
          if (value != null && jsonEncode(value).length > 8192) {
            throw const FormatException('Value too large');
          }
          return value;
        }
        if (r['pickedText'] == true && pickedText != null) {
          return prefs.setString(path, pickedText!);
        }
        final value = r['value'];
        if (value is List &&
            value.length <= 32 &&
            value.every((v) => v is String && v.length <= 256)) {
          return prefs.setStringList(path, value.cast<String>());
        }
        if (value is String && value.length <= 8192) {
          return prefs.setString(path, value);
        }
        throw const FormatException('Invalid storage value');
      default:
        throw const FormatException('Unknown page request');
    }
  }

  /// Windowed levels from the current output. Raw audio stays in the player.
  Future<List<List<num>>> _audioLevels(int epoch, Object? duration) async {
    final engine = player.audioEngine;
    if (engine is! AnalysisSampleSource) {
      throw const FormatException('Audio analysis unavailable');
    }
    final tap = engine as AnalysisSampleSource;
    final target = duration is int ? duration.clamp(100, 10000) : 1000;
    final buffer = Float32List(2048);
    final samples = <List<num>>[];
    final start = clock.elapsedMilliseconds;
    int last = -1;
    while (current(epoch) &&
        clock.elapsedMilliseconds - start < target + 5500) {
      final ms = player.precisePosition.inMilliseconds;
      if (player.playing && ms != last) {
        final n = tap.readAnalysisSamples(buffer),
            rate = tap.analysisSampleRate;
        if (n > 0 && rate > 0) {
          final alpha = 1 - math.exp(-2 * math.pi * 190 / rate);
          double bass = 0, energy = 0, flux = 0, prev = 0;
          for (int i = 0; i < n; i++) {
            final x = buffer[i];
            bass += alpha * (x - bass);
            energy += bass * bass;
            flux += (x - prev).abs();
            prev = x;
          }
          final stamp = (ms - 500 * n / rate).round().clamp(0, 86400000);
          if (samples.isNotEmpty &&
              (stamp < samples.last.first ||
                  stamp - samples.last.first > 900)) {
            samples.clear();
          }
          samples.add([stamp, math.sqrt(energy / n), flux / n]);
          last = ms;
          if (stamp - samples.first.first >= target) break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return samples;
  }

  void _input(List<Object> event) {
    if (view['animate'] != true) return;
    if (input.length >= 192) {
      if (event.first == 'move') return;
      input.removeAt(0);
    }
    input.add([...event, player.precisePosition.inMilliseconds]);
  }

  @override
  Widget build(BuildContext context) {
    final extent = view['size'];
    final w = extent is List && extent.length == 2 ? extent.first : null;
    final h = extent is List && extent.length == 2 ? extent.last : null;
    final size = Size(
      w is num ? w.clamp(1, 8192).toDouble() : 1000,
      h is num ? h.clamp(1, 8192).toDouble() : 500,
    );
    final actions = view['actions'];
    final hud = view['overlay'] == 'hud';
    final body = LayoutBuilder(
      builder: (context, box) {
        void pointer(String kind, PointerEvent e) => _input([
          kind,
          e.pointer,
          e.localPosition.dx * size.width / box.maxWidth,
          e.localPosition.dy * size.height / box.maxHeight,
        ]);
        final controls = Wrap(
          alignment: WrapAlignment.center,
          children: [
            if (actions is List)
              for (final a in actions.whereType<Map>().take(24))
                if (a['id'] is String && a['label'] is String)
                  TextButton(
                    onPressed: a['enabled'] == false
                        ? null
                        : () {
                            if (busy) {
                              queuedAction = a['id'] as String;
                            } else {
                              unawaited(_event('action', action: a['id']));
                            }
                          },
                    child: Text(a['label'] as String),
                  ),
          ],
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              left: 0,
              top: 0,
              width: 1,
              height: 1,
              child: IgnorePointer(child: workerView),
            ),
            ColoredBox(
              color: Color(
                view['background'] is int ? view['background'] : 0xff10151b,
              ),
            ),
            Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) => pointer('down', e),
              onPointerMove: (e) => pointer('move', e),
              onPointerUp: (e) => pointer('up', e),
              onPointerCancel: (e) => pointer('cancel', e),
              child: CustomPaint(
                key: const ValueKey('plugin-canvas'),
                painter: _CanvasPainter(size, view['polygons']),
              ),
            ),
            if (!hud || error != null)
              const ColoredBox(color: Color(0x99000000)),
            if (!hud || error != null)
              Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 48,
                    vertical: 16,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        view['heading']?.toString() ?? widget.page.title,
                        style: Theme.of(context).textTheme.headlineSmall,
                        textAlign: TextAlign.center,
                      ),
                      if (view['text'] != null || error != null)
                        Text(
                          error ?? view['text'].toString(),
                          textAlign: TextAlign.center,
                        ),
                      controls,
                    ],
                  ),
                ),
              )
            else ...[
              Align(
                alignment: Alignment.topCenter,
                child: SafeArea(child: controls),
              ),
              Center(
                child: IgnorePointer(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        view['heading']?.toString() ?? '',
                        style: Theme.of(context).textTheme.headlineMedium,
                      ),
                      Text(
                        view['text']?.toString() ?? '',
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),
              ),
            ],
            Positioned(
              top: 0,
              right: 0,
              child: CloseButton(
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ),
          ],
        );
      },
    );
    return Theme(
      data: ThemeData.dark(useMaterial3: true),
      child: Scaffold(
        body: SafeArea(
          child: Focus(
            focusNode: focus,
            onKeyEvent: (_, e) {
              final key = e.logicalKey.keyLabel.toLowerCase();
              final keys = view['keys'];
              if (view['animate'] != true ||
                  e is KeyRepeatEvent ||
                  keys is! List ||
                  !keys.contains(key)) {
                return KeyEventResult.ignored;
              }
              _input([e is KeyUpEvent ? 'keyup' : 'keydown', key]);
              return KeyEventResult.handled;
            },
            child: LayoutBuilder(
              builder: (_, b) => RotatedBox(
                quarterTurns:
                    widget.page.landscape && mobile && b.maxHeight > b.maxWidth
                    ? 1
                    : 0,
                child: body,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CanvasPainter extends CustomPainter {
  const _CanvasPainter(this.coordinates, this.polygons);
  final Size coordinates;
  final Object? polygons;
  @override
  void paint(Canvas canvas, Size size) {
    final shapes = polygons;
    if (shapes is! List) return;
    canvas.save();
    canvas.scale(
      size.width / coordinates.width,
      size.height / coordinates.height,
    );
    final paint = Paint();
    for (final p in shapes.take(4096)) {
      if (p is! List ||
          p.length < 7 ||
          p.length > 65 ||
          p.length.isEven ||
          p.first is! int ||
          !p.skip(1).every((v) => v is num && v.isFinite)) {
        continue;
      }
      final path = Path()..moveTo(p[1].toDouble(), p[2].toDouble());
      for (int i = 3; i < p.length; i += 2) {
        path.lineTo(p[i].toDouble(), p[i + 1].toDouble());
      }
      canvas.drawPath(path..close(), paint..color = Color(p.first as int));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CanvasPainter old) =>
      polygons != old.polygons || coordinates != old.coordinates;
}
