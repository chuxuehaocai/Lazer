import 'dart:math' as math;
import 'dart:typed_data';

/// Canonical tuning values shared by the upstream Swift and Web implementations.
class TuningProfile {
  TuningProfile({
    this.version = '1.0.0',
    List<double>? baseEdges,
    List<double>? gains,
    List<double>? exponents,
    List<double>? punch,
    List<double>? referenceKernel,
    this.punchBase = 1.05,
    this.gateLow = 0.35,
    this.slowTau = 0.8,
    this.deadbandLow = 0.01,
    this.deadbandHigh = 0.06,
    this.multiBandLowEdge = 40.0,
    List<double>? windowCalibration,
    this.subBandTrim = 0.85,
    SpringSettings? spring,
  }) : baseEdges = List<double>.of(
         baseEdges ??
             const <double>[20.0, 81.0, 170.0, 527.0, 1500.0, 4500.0, 10000.0],
       ),
       gains = List<double>.of(
         gains ?? const <double>[0.706, 0.706, 0.433, 0.433, 0.339, 0.300],
       ),
       exponents = List<double>.of(
         exponents ?? const <double>[1.15, 0.85, 0.75, 0.85, 0.70, 0.75],
       ),
       punch = List<double>.of(
         punch ?? const <double>[3.45, 2.07, 3.45, 11.5, 1.38, 1.38],
       ),
       referenceKernel = List<double>.of(
         referenceKernel ?? const <double>[0.5, 0.3, 0.2],
       ),
       windowCalibration = List<double>.of(
         windowCalibration ??
             const <double>[1.828, 1.765, 1.324, 1.351, 1.369, 1.424],
       ),
       spring = spring ?? SpringSettings();

  final String version;
  final List<double> baseEdges;
  final List<double> gains;
  final List<double> exponents;
  final List<double> punch;
  final List<double> referenceKernel;
  final double punchBase;
  final double gateLow;
  final double slowTau;
  final double deadbandLow;
  final double deadbandHigh;
  final double multiBandLowEdge;
  final List<double> windowCalibration;
  final double subBandTrim;
  final SpringSettings spring;

  static TuningProfile get defaultProfile => TuningProfile();
  static TuningProfile get standard => TuningProfile();
}

class SpringSettings {
  const SpringSettings({
    this.duration = 0.325,
    this.damping = 0.83,
    this.widthExpansion = 0.145,
    this.pauseDuration = 0.60,
    this.pauseDamping = 1.0,
  });

  final double duration;
  final double damping;
  final double widthExpansion;
  final double pauseDuration;
  final double pauseDamping;
}

/// Frequency-band layout and calibration helpers.
class BandLayout {
  BandLayout({
    required List<double> edges,
    List<int>? parent,
    this.binWidth = 0,
  }) : edges = List<double>.of(edges),
       parent = List<int>.of(
         parent ??
             List<int>.generate(math.max(0, edges.length - 1), (int i) => i),
       );

  static const List<double> defaultBaseEdges = <double>[
    20.0,
    81.0,
    170.0,
    527.0,
    1500.0,
    4500.0,
    10000.0,
  ];

  final List<double> edges;
  final List<int> parent;
  final double binWidth;

  int get count => math.max(0, edges.length - 1);

  List<double> get centres => <double>[
    for (int i = 0; i < count; i++) math.sqrt(edges[i] * edges[i + 1]),
  ];

  List<double> get widths => <double>[
    for (int i = 0; i < count; i++) edges[i + 1] - edges[i],
  ];

  List<double> get octaves => <double>[
    for (int i = 0; i < count; i++) _log2(edges[i + 1] / edges[i]),
  ];

  List<double> get densityScale {
    final List<double> result = <double>[];
    for (int i = 0; i < count; i++) {
      final int p = parent[i].clamp(0, 5).toInt();
      if (binWidth <= 0) {
        final double parentWidth =
            defaultBaseEdges[p + 1] - defaultBaseEdges[p];
        result.add(parentWidth / widths[i]);
      } else {
        final double selfBins = binCount(edges[i], edges[i + 1]);
        final double parentLo = p == 0 ? edges[0] : defaultBaseEdges[p];
        final double parentBins = binCount(parentLo, defaultBaseEdges[p + 1]);
        result.add(parentBins / selfBins);
      }
    }
    return result;
  }

  double binCount(double low, double high) {
    if (binWidth <= 0) return 1.0;
    final double first = (low / binWidth).ceilToDouble();
    final double last = (high / binWidth).ceilToDouble();
    return math.max(1.0, last - first);
  }

  /// Smoothstep-interpolates a six-element calibration vector in log frequency.
  static double smoothCal(
    List<double> values,
    double frequency, {
    List<double> baseEdges = defaultBaseEdges,
  }) {
    if (values.length < 6) return values.isEmpty ? 0 : values.first;
    final List<double> anchors = <double>[
      for (int i = 0; i < 6; i++)
        _log2(math.sqrt(baseEdges[i] * baseEdges[i + 1])),
    ];
    final double x = _log2(math.max(frequency, 1e-9));
    if (x <= anchors[0]) return values[0];
    if (x >= anchors[5]) return values[5];
    for (int i = 0; i < 5; i++) {
      if (x < anchors[i + 1]) {
        final double t = (x - anchors[i]) / (anchors[i + 1] - anchors[i]);
        final double smooth = t * t * (3.0 - 2.0 * t);
        return values[i] + (values[i + 1] - values[i]) * smooth;
      }
    }
    return values[5];
  }

  /// Builds the dynamic log-spaced layout used when more than six bars are shown.
  static BandLayout make(
    int bandCount,
    double binWidth, {
    List<double> baseEdges = defaultBaseEdges,
    double lowEdge = 40.0,
  }) {
    final List<double> base = List<double>.of(baseEdges);
    if (bandCount <= 6) {
      return BandLayout(
        edges: base,
        parent: List<int>.generate(math.max(0, base.length - 1), (int i) => i),
        binWidth: binWidth,
      );
    }

    final double firstLow = math.min(math.max(lowEdge, 20.0), base[1] * 0.9);
    final List<double> lows = <double>[
      for (int i = 0; i < 6; i++) i == 0 ? firstLow : base[i],
    ];
    int firstBin(int p) => (lows[p] / binWidth - 1e-9).ceil();
    int lastBin(int p) => (base[p + 1] / binWidth - 1e-9).ceil();

    final List<int> available = <int>[
      for (int p = 0; p < 6; p++) math.max(1, lastBin(p) - firstBin(p)),
    ];
    final List<double> octaves = <double>[
      for (int p = 0; p < 6; p++) _log2(base[p + 1] / lows[p]),
    ];
    final double totalOctaves = octaves.fold<double>(
      0,
      (double a, double b) => a + b,
    );
    final List<double> ideal = <double>[
      for (final double octave in octaves) bandCount * octave / totalOctaves,
    ];
    final List<int> allocation = <int>[
      for (int p = 0; p < 6; p++)
        math.min(math.max(1, ideal[p].floor()), available[p]),
    ];
    final List<double> carry = <double>[
      for (int p = 0; p < 6; p++) ideal[p] - ideal[p].floor(),
    ];
    int delta = bandCount - allocation.fold<int>(0, (int a, int b) => a + b);

    while (delta > 0) {
      int best = -1;
      double bestCarry = -double.infinity;
      for (int p = 0; p < 6; p++) {
        if (allocation[p] < available[p] && carry[p] > bestCarry) {
          best = p;
          bestCarry = carry[p];
        }
      }
      if (best < 0) break;
      allocation[best]++;
      carry[best]--;
      delta--;
    }
    while (delta < 0) {
      int best = -1;
      double bestCarry = double.infinity;
      for (int p = 0; p < 6; p++) {
        if (allocation[p] > 1 && carry[p] < bestCarry) {
          best = p;
          bestCarry = carry[p];
        }
      }
      if (best < 0) break;
      allocation[best]--;
      carry[best]++;
      delta++;
    }
    while (delta > 0) {
      int best = 0;
      double bestRatio = -double.infinity;
      for (int p = 0; p < 6; p++) {
        final double ratio = octaves[p] / allocation[p];
        if (ratio > bestRatio) {
          best = p;
          bestRatio = ratio;
        }
      }
      allocation[best]++;
      delta--;
    }

    final List<double> resultEdges = <double>[];
    final List<int> resultParents = <int>[];
    for (int p = 0; p < 6; p++) {
      final double low = lows[p];
      final double high = base[p + 1];
      final int b0 = firstBin(p);
      final int b1 = lastBin(p);
      final int bands = math.max(
        1,
        math.min(allocation[p], math.max(1, b1 - b0)),
      );
      final List<int> bounds = <int>[b0];
      for (int j = 1; j < bands; j++) {
        final double hz = low * math.pow(high / low, j / bands).toDouble();
        int bound = (hz / binWidth - 1e-9).ceil();
        bound = math.max(bound, bounds.last + 1);
        bound = math.min(bound, b1 - (bands - j));
        bounds.add(bound);
      }
      bounds.add(b1);
      for (int j = 0; j < bands; j++) {
        final double edge = j == 0 ? low : bounds[j] * binWidth;
        resultEdges.add(edge.clamp(low, high).toDouble());
        resultParents.add(p);
      }
    }
    resultEdges.add(base[6]);
    return BandLayout(
      edges: resultEdges,
      parent: resultParents,
      binWidth: binWidth,
    );
  }

  bool isWholeParentBand(
    int index, {
    List<double> baseEdges = defaultBaseEdges,
  }) {
    if (index >= parent.length) return false;
    final int p = parent[index].clamp(0, 5).toInt();
    return (edges[index] - baseEdges[p]).abs() < 0.01 &&
        (edges[index + 1] - baseEdges[p + 1]).abs() < 0.01;
  }
}

/// Fixed-size ring buffer containing the most recent mono PCM samples.
class CircularBuffer {
  CircularBuffer([int capacity = 2048])
    : capacity = math.max(1, capacity),
      _buffer = Float64List(math.max(1, capacity));

  final int capacity;
  final Float64List _buffer;
  int _writeIndex = 0;
  int _filled = 0;

  void push(List<double> samples) {
    if (samples.isEmpty) return;
    if (samples.length >= capacity) {
      final int start = samples.length - capacity;
      for (int i = 0; i < capacity; i++) {
        _buffer[i] = samples[start + i];
      }
      _writeIndex = 0;
      _filled = capacity;
      return;
    }
    for (final double sample in samples) {
      _buffer[_writeIndex] = sample;
      _writeIndex = (_writeIndex + 1) % capacity;
      _filled = math.min(capacity, _filled + 1);
    }
  }

  List<double> snapshot() {
    final List<double> result = List<double>.filled(capacity, 0);
    if (_filled == 0) return result;
    final int start = (_writeIndex - _filled + capacity) % capacity;
    final int targetStart = capacity - _filled;
    for (int i = 0; i < _filled; i++) {
      result[targetStart + i] = _buffer[(start + i) % capacity];
    }
    return result;
  }

  void reset() {
    _buffer.fillRange(0, capacity, 0);
    _writeIndex = 0;
    _filled = 0;
  }
}

/// Hann-windowed real FFT matching the upstream magnitude normalization.
class RealFFT {
  RealFFT([this.fftSize = 2048])
    : halfSize = fftSize ~/ 2,
      _window = Float64List(fftSize),
      _bitReverse = Int32List(fftSize),
      _cosTable = Float64List(fftSize),
      _sinTable = Float64List(fftSize),
      _real = Float64List(fftSize),
      _imag = Float64List(fftSize),
      _mags = Float64List(fftSize ~/ 2) {
    if (fftSize < 2 || (fftSize & (fftSize - 1)) != 0) {
      throw ArgumentError.value(
        fftSize,
        'fftSize',
        'must be a power of two >= 2',
      );
    }
    final int bits = _log2(fftSize.toDouble()).round();
    for (int i = 0; i < fftSize; i++) {
      int reversed = 0;
      for (int bit = 0; bit < bits; bit++) {
        reversed = (reversed << 1) | ((i >> bit) & 1);
      }
      _bitReverse[i] = reversed;
      _window[i] = 0.5 - 0.5 * math.cos(2.0 * math.pi * i / fftSize);
      final double angle = -2.0 * math.pi * i / fftSize;
      _cosTable[i] = math.cos(angle);
      _sinTable[i] = math.sin(angle);
    }
  }

  final int fftSize;
  final int halfSize;
  final Float64List _window;
  final Int32List _bitReverse;
  final Float64List _cosTable;
  final Float64List _sinTable;
  final Float64List _real;
  final Float64List _imag;
  final Float64List _mags;

  List<double> computeMagnitudes(List<double> samples) {
    if (samples.length < fftSize) return const <double>[];
    for (int i = 0; i < fftSize; i++) {
      final int index = _bitReverse[i];
      _real[index] = samples[i] * _window[i];
      _imag[index] = 0;
    }
    for (int size = 2; size <= fftSize; size <<= 1) {
      final int half = size >> 1;
      final int step = fftSize ~/ size;
      for (int j = 0; j < half; j++) {
        final int tableIndex = j * step;
        final double wr = _cosTable[tableIndex];
        final double wi = _sinTable[tableIndex];
        for (int i = j; i < fftSize; i += size) {
          final int other = i + half;
          final double tr = wr * _real[other] - wi * _imag[other];
          final double ti = wr * _imag[other] + wi * _real[other];
          final double real = _real[i];
          final double imag = _imag[i];
          _real[other] = real - tr;
          _imag[other] = imag - ti;
          _real[i] = real + tr;
          _imag[i] = imag + ti;
        }
      }
    }

    final double scale = 1.0 / halfSize;
    _mags[0] =
        2.0 *
        math.sqrt(_real[0] * _real[0] + _real[halfSize] * _real[halfSize]) *
        scale;
    for (int k = 1; k < halfSize; k++) {
      _mags[k] =
          2.0 * math.sqrt(_real[k] * _real[k] + _imag[k] * _imag[k]) * scale;
    }
    return List<double>.of(_mags);
  }

  static List<double> bands(
    List<double> magnitudes,
    double binWidth,
    BandLayout layout, {
    bool cleanAssignment = false,
  }) {
    final int count = layout.count;
    if (count <= 0 || magnitudes.isEmpty) return const <double>[];
    final double kFactor = 2.0 * math.sqrt(8.0 / 3.0);
    final List<double> result = List<double>.filled(count, 0);
    int band = 0;
    for (int k = 0; k < magnitudes.length; k++) {
      final double frequency = k * binWidth;
      final double magnitude = magnitudes[k];
      if (cleanAssignment) {
        if (frequency < layout.edges[0] || frequency >= layout.edges[count]) {
          continue;
        }
        while (band + 1 < count && frequency >= layout.edges[band + 1]) {
          band++;
        }
        result[band] += magnitude;
        continue;
      }
      final double low = layout.edges[band];
      final double high = layout.edges[band + 1];
      if (frequency < low || frequency > high) {
        if (band + 1 < count && frequency >= high) {
          while (band + 1 < count && frequency >= layout.edges[band + 1]) {
            band++;
          }
        }
        result[band] += magnitude / (high - low);
      } else {
        result[band] += magnitude;
      }
    }
    for (int i = 0; i < count; i++) {
      result[i] *= kFactor;
    }
    return result;
  }
}

/// Per-band dynamic range, attack and noise-gate processing chain.
class SpectrumChain {
  SpectrumChain({
    required this.bandCount,
    required this.layout,
    TuningProfile? profile,
  }) : _profile = profile ?? TuningProfile.defaultProfile,
       gain = <double>[],
       exponent = <double>[],
       punch = <double>[],
       _history = <List<double>>[],
       _slow = <double>[],
       output = <double>[] {
    _rebuildCalibration();
    _resetState();
  }

  final int bandCount;
  final BandLayout layout;
  TuningProfile _profile;
  List<double> gain;
  List<double> exponent;
  List<double> punch;
  List<List<double>> _history;
  List<double> _slow;
  final List<double> output;

  void _rebuildCalibration() {
    final List<double> centres = layout.centres;
    gain = <double>[
      for (final double frequency in centres)
        BandLayout.smoothCal(
          _profile.gains,
          frequency,
          baseEdges: _profile.baseEdges,
        ),
    ];
    exponent = <double>[
      for (final double frequency in centres)
        BandLayout.smoothCal(
          _profile.exponents,
          frequency,
          baseEdges: _profile.baseEdges,
        ),
    ];
    punch = <double>[
      for (final double frequency in centres)
        BandLayout.smoothCal(
          _profile.punch,
          frequency,
          baseEdges: _profile.baseEdges,
        ),
    ];
  }

  void updateProfile(TuningProfile profile) {
    _profile = profile;
    _rebuildCalibration();
  }

  void _resetState() {
    final int count = math.max(1, layout.count);
    _history = <List<double>>[
      List<double>.filled(count, 0),
      List<double>.filled(count, 0),
      List<double>.filled(count, 0),
    ];
    _slow = List<double>.filled(count, 0);
    output
      ..clear()
      ..addAll(List<double>.filled(count, 0));
  }

  List<double> step(
    List<double> acc,
    double dt, {
    double reactivity = 1.0,
    double noiseGateScale = 1.0,
    TuningProfile? profile,
  }) {
    if (profile != null && !identical(profile, _profile)) {
      updateProfile(profile);
    }
    final int count = output.length;
    if (count == 0) return output;
    final List<double> value = List<double>.filled(count, 0);
    for (int i = 0; i < count; i++) {
      final double energy = i < acc.length ? acc[i] : 0;
      final double raw = energy * gain[i];
      value[i] = math
          .pow(math.max(0.0, raw), exponent[i])
          .toDouble()
          .clamp(0.0, 1.0)
          .toDouble();
    }
    final double stepDt = dt.clamp(0.001, 0.2).toDouble();
    final double alpha =
        1.0 - math.exp(-stepDt / math.max(1e-6, _profile.slowTau));
    for (int i = 0; i < count; i++) {
      _slow[i] += (value[i] - _slow[i]) * alpha;
    }

    final List<double> smoothed = List<double>.filled(count, 0);
    for (int k = 0; k < _profile.referenceKernel.length; k++) {
      final List<double> source = _history[math.min(k, 2)];
      final double weight = _profile.referenceKernel[k];
      for (int i = 0; i < count; i++) {
        smoothed[i] += weight * source[i];
      }
    }
    final double low = _profile.deadbandLow * math.max(0.0, noiseGateScale);
    final double high = _profile.deadbandHigh * math.max(0.0, noiseGateScale);
    for (int i = 0; i < count; i++) {
      final double rise = math.max(0.0, value[i] - smoothed[i]);
      final double gate = (1.0 - _slow[i] / math.max(1e-6, _profile.gateLow))
          .clamp(0.0, 1.0)
          .toDouble();
      final double amount =
          (punch[i] * gate + _profile.punchBase) * math.max(0.0, reactivity);
      final double shape = high > low
          ? ((rise - low) / (high - low)).clamp(0.0, 1.0).toDouble()
          : 1.0;
      output[i] = (value[i] + amount * rise * shape).clamp(0.0, 1.0).toDouble();
    }
    _history[2] = _history[1];
    _history[1] = _history[0];
    _history[0] = value;
    return output;
  }

  void reset() => _resetState();
}

/// Projects one magnitude spectrum onto a display's bands and advances its envelope.
class SpectrumBands {
  SpectrumBands({
    int bandCount = 6,
    double sampleRate = 48000.0,
    TuningProfile? tuningProfile,
    double reactivity = 1.0,
    double noiseGateScale = 1.0,
    double inputGain = 1.0,
  }) : bandCount = math.max(1, bandCount),
       sampleRate = math.max(1.0, sampleRate),
       tuningProfile = tuningProfile ?? TuningProfile.defaultProfile,
       reactivity = math.max(0.0, reactivity),
       noiseGateScale = math.max(0.0, noiseGateScale),
       inputGain = math.max(0.0, inputGain) {
    final double binWidth = this.sampleRate / windowSize;
    _baseLayout = BandLayout(
      edges: this.tuningProfile.baseEdges,
      parent: List<int>.generate(
        math.max(0, this.tuningProfile.baseEdges.length - 1),
        (int i) => i,
      ),
      binWidth: binWidth,
    );
    _layout = BandLayout.make(
      this.bandCount,
      binWidth,
      baseEdges: this.tuningProfile.baseEdges,
      lowEdge: this.tuningProfile.multiBandLowEdge,
    );
    _chain = SpectrumChain(
      bandCount: this.bandCount,
      layout: _layout,
      profile: this.tuningProfile,
    );
  }

  static const int fftSize = 2048;
  final int bandCount;
  final double sampleRate;
  int get windowSize => fftSize;
  double reactivity;
  double noiseGateScale;
  double inputGain;
  TuningProfile tuningProfile;
  late final BandLayout _layout;
  late final BandLayout _baseLayout;
  late final SpectrumChain _chain;

  List<double> stepMagnitudes(List<double> magnitudes, double dt) {
    if (magnitudes.isEmpty) {
      return _chain.step(
        List<double>.filled(bandCount, 0),
        dt,
        reactivity: reactivity,
        noiseGateScale: noiseGateScale,
        profile: tuningProfile,
      );
    }
    final double binWidth = sampleRate / windowSize;
    final List<double> baseMagnitudes = RealFFT.bands(
      magnitudes,
      binWidth,
      _baseLayout,
    );
    final List<double> coarse = <double>[
      for (int i = 0; i < math.min(6, baseMagnitudes.length); i++)
        baseMagnitudes[i] / tuningProfile.windowCalibration[i],
    ];

    final List<double> accumulators;
    if (bandCount <= 6) {
      accumulators = coarse;
    } else {
      final List<double> rows = RealFFT.bands(
        magnitudes,
        binWidth,
        _layout,
        cleanAssignment: true,
      );
      final List<double> weights = _layout.densityScale;
      accumulators = List<double>.filled(_layout.count, 0);
      for (int i = 0; i < _layout.count; i++) {
        final int p = _layout.parent[i].clamp(0, 5).toInt();
        final double scale = tuningProfile.windowCalibration[p];
        accumulators[i] =
            _layout.isWholeParentBand(i, baseEdges: tuningProfile.baseEdges)
            ? coarse[p]
            : rows[i] * weights[i] / scale * tuningProfile.subBandTrim;
      }
    }
    if (inputGain != 1.0) {
      final double gainValue = math.max(0.0, inputGain);
      for (int i = 0; i < accumulators.length; i++) {
        accumulators[i] *= gainValue;
      }
    }
    return _chain.step(
      accumulators,
      dt,
      reactivity: reactivity,
      noiseGateScale: noiseGateScale,
      profile: tuningProfile,
    );
  }

  void reset() => _chain.reset();
}

/// Standalone analyzer for callers feeding their own stream of PCM chunks.
class SpectrumAnalyzer extends SpectrumBands {
  SpectrumAnalyzer({
    super.bandCount,
    super.sampleRate,
    super.tuningProfile,
    super.reactivity,
    super.noiseGateScale,
    super.inputGain,
  });

  final CircularBuffer _buffer = CircularBuffer(SpectrumBands.fftSize);
  final RealFFT _fft = RealFFT(SpectrumBands.fftSize);

  void pushSamples(List<double> samples) => _buffer.push(samples);

  List<double> step(double dt) =>
      stepMagnitudes(_fft.computeMagnitudes(_buffer.snapshot()), dt);

  @override
  void reset() {
    _buffer.reset();
    super.reset();
  }

  static int recommendedBandCount(
    double width, {
    int baseline = 6,
    double baseWidth = 168.0,
    double step = 28.0,
  }) {
    if (width <= baseWidth || step <= 0) return baseline;
    return baseline + math.max(0, ((width - baseWidth) / step).floor());
  }
}

/// Exact closed-form second-order damped oscillator.
class CapsuleSpringSolver {
  CapsuleSpringSolver({double response = 0.2282, double dampingFraction = 0.83})
    : response = math.max(0.001, response).toDouble(),
      dampingFraction = math.max(0.0, dampingFraction).toDouble();

  double response;
  double dampingFraction;

  factory CapsuleSpringSolver.fromDuration(
    double duration, {
    double dampingFraction = 0.83,
  }) {
    final double omega = 8.95 / math.max(0.01, duration);
    return CapsuleSpringSolver(
      response: 2.0 * math.pi / omega,
      dampingFraction: dampingFraction,
    );
  }

  static ({double position, double velocity}) solve({
    required double position,
    required double velocity,
    required double target,
    required double omega,
    required double zeta,
    required double dt,
  }) {
    if (omega <= 0 || dt <= 0) return (position: position, velocity: velocity);
    final double d0 = position - target;
    final double v0 = velocity;
    const double edge = 0.0001;
    if (zeta < 1.0 - edge) {
      final double omegaD = omega * math.sqrt(math.max(0.0, 1.0 - zeta * zeta));
      final double e = math.exp(-zeta * omega * dt);
      final double cosw = math.cos(omegaD * dt);
      final double sinw = math.sin(omegaD * dt);
      final double a = d0;
      final double b = (v0 + zeta * omega * d0) / math.max(1e-12, omegaD);
      final double d = e * (a * cosw + b * sinw);
      final double nextVelocity =
          e *
          (-zeta * omega * (a * cosw + b * sinw) +
              omegaD * (-a * sinw + b * cosw));
      return (position: target + d, velocity: nextVelocity);
    }
    if (zeta <= 1.0 + edge) {
      final double e = math.exp(-omega * dt);
      final double a = d0;
      final double b = v0 + omega * d0;
      final double d = (a + b * dt) * e;
      final double nextVelocity = (b - omega * (a + b * dt)) * e;
      return (position: target + d, velocity: nextVelocity);
    }
    final double s = math.sqrt(math.max(0.0, zeta * zeta - 1.0));
    final double r1 = -omega * (zeta - s);
    final double r2 = -omega * (zeta + s);
    final double denominator = r2 - r1;
    final double c2 = denominator.abs() > 1e-12
        ? (v0 - r1 * d0) / denominator
        : 0;
    final double c1 = d0 - c2;
    final double e1 = math.exp(r1 * dt);
    final double e2 = math.exp(r2 * dt);
    return (
      position: target + c1 * e1 + c2 * e2,
      velocity: c1 * r1 * e1 + c2 * r2 * e2,
    );
  }

  static ({double position, double velocity}) step({
    required double position,
    required double velocity,
    required double target,
    required double omega,
    required double zeta,
    required double dt,
  }) => solve(
    position: position,
    velocity: velocity,
    target: target,
    omega: omega,
    zeta: zeta,
    dt: dt,
  );
}

/// Stateful spring follower for a collection of capsule heights.
class CapsuleSpringFollower {
  CapsuleSpringFollower({int count = 6, CapsuleSpringSolver? solver})
    : count = math.max(1, count),
      solver = solver ?? CapsuleSpringSolver.fromDuration(0.325),
      positions = List<double>.filled(math.max(1, count), 0),
      velocities = List<double>.filled(math.max(1, count), 0);

  int count;
  CapsuleSpringSolver solver;
  List<double> positions;
  List<double> velocities;

  void setCount(int newCount) {
    final int nextCount = math.max(1, newCount);
    if (nextCount == count) return;
    final List<double> nextPositions = List<double>.filled(nextCount, 0);
    final List<double> nextVelocities = List<double>.filled(nextCount, 0);
    final int copyLength = math.min(count, nextCount);
    for (int i = 0; i < copyLength; i++) {
      nextPositions[i] = positions[i];
      nextVelocities[i] = velocities[i];
    }
    count = nextCount;
    positions = nextPositions;
    velocities = nextVelocities;
  }

  /// Limit a new audio target to one frame of response after a missed vsync.
  /// A fixed target, such as rest, can advance over the full elapsed interval.
  List<double> step({
    required List<double> targets,
    required double dt,
    bool limitFrameGap = true,
  }) {
    final double frameDt = limitFrameGap ? dt.clamp(0.0, 1.0 / 30) : dt;
    if (frameDt <= 0) return positions;
    final double omega = 2.0 * math.pi / math.max(0.001, solver.response);
    final int limit = math.min(count, targets.length);
    for (int i = 0; i < limit; i++) {
      final result = CapsuleSpringSolver.solve(
        position: positions[i],
        velocity: velocities[i],
        target: targets[i],
        omega: omega,
        zeta: solver.dampingFraction,
        dt: frameDt,
      );
      positions[i] = result.position;
      velocities[i] = result.velocity;
    }
    return positions;
  }

  bool isSettled(
    List<double> targets, {
    double positionEpsilon = 0.0008,
    double velocityEpsilon = 0.0016,
  }) {
    final int limit = math.min(count, targets.length);
    for (int i = 0; i < limit; i++) {
      if ((targets[i] - positions[i]).abs() > positionEpsilon ||
          velocities[i].abs() > velocityEpsilon) {
        return false;
      }
    }
    return true;
  }

  void reset([double initialValue = 0]) {
    positions = List<double>.filled(count, initialValue);
    velocities = List<double>.filled(count, 0);
  }
}

/// Base-2 logarithm helper kept local so the core remains dependency-free.
double _log2(double value) => math.log(value) / math.ln2;

/// Public Alwave-prefixed names for widget and feature integrations.
typedef AlwaveTuningProfile = TuningProfile;
typedef AlwaveBandLayout = BandLayout;
typedef AlwaveSpectrumChain = SpectrumChain;
typedef AlwaveSpectrumAnalyzer = SpectrumAnalyzer;
typedef AlwaveCapsuleSpringFollower = CapsuleSpringFollower;
typedef AlwaveCapsuleSpringSolver = CapsuleSpringSolver;
