import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as path;

import 'audio_engine.dart';

/// On-demand PCM from this process's desktop playback. A missing or unsupported
/// capture library leaves the player running and the analysis source empty.
class DesktopOutputSamples extends PlaybackOutputSamples
    implements Finalizable {
  DesktopOutputSamples({this._libraryPath});

  static const _window = 2048;
  static final _bundled = _DesktopOutputBindings.open(_bundledLibraryPath());
  static final _freeBuffer = NativeFinalizer(malloc.nativeFree);

  final String? _libraryPath;
  late final _DesktopOutputBindings? _bindings = _libraryPath == null
      ? _bundled
      : _DesktopOutputBindings.open(_libraryPath);
  Pointer<Void> _handle = nullptr;
  Pointer<Float> _buffer = nullptr;
  Float32List? _bufferView;
  bool _initialized = false;
  bool _enabled = true;
  bool _disposed = false;

  static String? _bundledLibraryPath() {
    final directory = path.dirname(Platform.resolvedExecutable);
    if (Platform.isWindows) {
      return path.join(directory, 'lazer-output-samples.dll');
    }
    if (Platform.isLinux) {
      return path.join(directory, 'lib', 'liblazer-output-samples.so');
    }
    return null;
  }

  _DesktopOutputBindings? _requestCapture() {
    if (!_enabled || _disposed) return null;
    if (!_initialized) {
      _initialized = true;
      final bindings = _bindings;
      if (bindings != null) {
        _handle = bindings.create();
        if (_handle != nullptr) {
          bindings.finalizer.attach(this, _handle, detach: this);
        }
      }
    }
    return _handle == nullptr ? null : _bindings;
  }

  /// Enables lazy capture on the next availability check or sample read.
  void start() {
    if (!_disposed) _enabled = true;
  }

  @override
  bool get hasAnalysisSamples {
    final bindings = _requestCapture();
    return bindings != null && bindings.read(_handle, nullptr, 1) > 0;
  }

  @override
  double get analysisSampleRate =>
      _enabled && _handle != nullptr ? _bindings!.sampleRate.toDouble() : 0;

  @override
  int readAnalysisSamples(Float32List out) {
    if (out.isEmpty) return 0;
    final bindings = _requestCapture();
    if (bindings == null) return 0;
    if (_buffer == nullptr) {
      _buffer = malloc<Float>(_window);
      _freeBuffer.attach(this, _buffer.cast(), detach: this);
      _bufferView = _buffer.asTypedList(_window);
    }
    final count = bindings.read(_handle, _buffer, out.length.clamp(0, _window));
    if (count > 0) out.setRange(0, count, _bufferView!);
    return count;
  }

  /// Clears the previous playback window and invalidates queued capture data.
  @override
  void reset() {
    if (_handle != nullptr) _bindings!.reset(_handle);
  }

  /// Stops capture and ignores sample requests until [start]. Without sample
  /// requests, capture also retires automatically while this tap is enabled.
  void stop() {
    _enabled = false;
    if (_handle != nullptr) _bindings!.stop(_handle);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_handle != nullptr) {
      final bindings = _bindings!;
      bindings.finalizer.detach(this);
      bindings.destroy(_handle);
      _handle = nullptr;
    }
    if (_buffer != nullptr) {
      _freeBuffer.detach(this);
      malloc.free(_buffer);
      _buffer = nullptr;
      _bufferView = null;
    }
  }
}

typedef _NativeHandleOperation = Void Function(Pointer<Void>);
typedef _HandleOperation = void Function(Pointer<Void>);

class _DesktopOutputBindings {
  _DesktopOutputBindings(DynamicLibrary library)
    : sampleRate = library.lookupFunction<Uint32 Function(), int Function()>(
        'lazer_output_samples_rate',
      )(),
      create = library
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'lazer_output_samples_create',
          ),
      read = library
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Float>, Int32),
            int Function(Pointer<Void>, Pointer<Float>, int)
          >('lazer_output_samples_read'),
      reset = library.lookupFunction<_NativeHandleOperation, _HandleOperation>(
        'lazer_output_samples_reset',
      ),
      stop = library.lookupFunction<_NativeHandleOperation, _HandleOperation>(
        'lazer_output_samples_stop',
      ),
      destroy = library
          .lookupFunction<_NativeHandleOperation, _HandleOperation>(
            'lazer_output_samples_destroy',
          ),
      finalizer = NativeFinalizer(
        library.lookup<NativeFunction<_NativeHandleOperation>>(
          'lazer_output_samples_destroy',
        ),
      );

  final int sampleRate;
  final Pointer<Void> Function() create;
  final int Function(Pointer<Void>, Pointer<Float>, int) read;
  final _HandleOperation reset;
  final _HandleOperation stop;
  final _HandleOperation destroy;
  final NativeFinalizer finalizer;

  static _DesktopOutputBindings? open(String? filename) {
    if (filename == null) return null;
    DynamicLibrary? library;
    try {
      library = DynamicLibrary.open(filename);
      final version = library.lookupFunction<Uint32 Function(), int Function()>(
        'lazer_output_samples_abi_version',
      );
      if (version() == 1) return _DesktopOutputBindings(library);
    } on ArgumentError {
      // A missing library or entry point makes this optional tap unavailable.
    }
    library?.close();
    return null;
  }
}
