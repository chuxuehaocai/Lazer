// i18n:data — user-facing errors are translated when displayed.
import 'dart:convert';
import 'dart:math' as math;
import '../data/models.dart';
import 'model.dart';
import 'plugin_draft.dart';

class ChatLine {
  ChatLine(this.role, this.text, {this.filename, this.songs = const []});
  final String role, text;
  final String? filename;
  final List<Track> songs;
  String get contextText => [
    text,
    if (filename != null) '[file: $filename]',
    if (songs.isNotEmpty)
      songs
          .map((t) => '${excerpt(t.title, 60)} — ${excerpt(t.artist, 48)}')
          .join(', '),
  ].where((s) => s.isNotEmpty).join('\n');
  Json toJson() => {
    'role': role,
    'text': text,
    if (filename != null) 'file': filename,
    if (songs.isNotEmpty) 'songs': songs.map((s) => s.toJson()).toList(),
  };
  factory ChatLine.restore(Json j) => ChatLine(
    j['role'],
    j['text'],
    filename: j['file'],
    songs: [for (final t in j['songs'] ?? []) Track.fromJson(t)],
  );
}

class ChatUsage {
  int input = 0, output = 0, cached = 0, cacheDenominator = 0;
  int calls = 0, missingInput = 0, missingOutput = 0;
  int context = 0, window = 0, compressed = 0;
  bool estimated = true;
  void record(ModelUsage usage, int estimate, int limit, int omitted) {
    calls++;
    if (usage.input != null) {
      input += usage.input!;
    } else {
      missingInput++;
    }
    if (usage.output != null) {
      output += usage.output!;
    } else {
      missingOutput++;
    }
    if (usage.cached != null && usage.input != null) {
      cached += usage.cached!;
      cacheDenominator += usage.input!;
    }
    estimated = usage.input == null;
    context = usage.input ?? estimate;
    window = limit;
    compressed = omitted;
  }

  Json toJson() => {
    'input': input,
    'output': output,
    'cached': cached,
    'denominator': cacheDenominator,
    'calls': calls,
    'missingInput': missingInput,
    'missingOutput': missingOutput,
    'context': context,
    'window': window,
    'compressed': compressed,
    'estimated': estimated,
  };
  ChatUsage();
  ChatUsage.restore(Json j) {
    input = j['input'];
    output = j['output'];
    cached = j['cached'];
    cacheDenominator = j['denominator'];
    calls = j['calls'];
    missingInput = j['missingInput'];
    missingOutput = j['missingOutput'];
    context = j['context'];
    window = j['window'];
    compressed = j['compressed'];
    estimated = j['estimated'];
  }
}

class RitsuChat {
  RitsuChat(
    this.id,
    this.title, {
    List<ChatLine>? lines,
    ChatUsage? usage,
    this.draft,
  }) : lines = lines ?? [],
       usage = usage ?? ChatUsage();
  final String id;
  String title;
  RitsuPluginDraft? draft;
  final List<ChatLine> lines;
  final ChatUsage usage;
  String encode() => jsonEncode({
    'title': title,
    'lines': lines.map((s) => s.toJson()).toList(),
    'usage': usage.toJson(),
    if (draft != null) 'pluginDraft': draft!.toJson(),
  });
  factory RitsuChat.restore(String id, String raw) {
    final data = jsonDecode(raw);
    RitsuPluginDraft? draft;
    if (data['pluginDraft'] case final Map stored) {
      try {
        draft = RitsuPluginDraft.restore(id, stored);
      } on Object {
        // A damaged project should not hide the conversation it belongs to.
      }
    }
    return RitsuChat(
      id,
      data['title'],
      lines: [for (final l in data['lines']) ChatLine.restore(l)],
      usage: ChatUsage.restore(data['usage']),
      draft: draft,
    );
  }
}

/// Keep whole recent turns, then use short excerpts of older user goals and replies.
/// Build the summary locally so compaction never costs another model call.
({List<ModelMessage> messages, int tokens, int compressed}) packContext(
  String system,
  List<ChatLine> history,
  List<ModelMessage> current,
  int window, {
  int maxOutput = RitsuClient.outputLimit,
}) {
  final turn = current.toList();
  var shortenedTools = 0;
  var tokens =
      estimateTokens(system) +
      20 +
      current.fold<int>(0, (n, m) => n + m.estimatedTokens);
  final budget = window - maxOutput - (window * .05).ceil();
  // Earlier catalogue pages can get large during a multi-step lookup. Keep
  // the current question and the latest tool result intact.
  for (var i = 2; tokens > budget && i < turn.length - 1; i += 2) {
    final result = turn[i];
    if (!result.text.startsWith('TOOL DATA: ') || result.text.length < 180) {
      continue;
    }
    final brief = ModelMessage('user', excerpt(result.text, 150));
    turn[i] = brief;
    tokens -= result.estimatedTokens - brief.estimatedTokens;
    shortenedTools++;
  }
  if (tokens > budget) throw const RitsuFailure('内容超过上下文窗口，请缩短消息或附件。');
  final recent = <ModelMessage>[];
  // Cap the transcript even for very large models. Leave headroom for tools.
  var room = math.min(budget - tokens, 3600);
  var start = history.length;
  while (start >= 2) {
    final pair = [
      for (final line in history.getRange(start - 2, start))
        ModelMessage(line.role, line.contextText),
    ];
    final cost = pair.fold<int>(0, (n, m) => n + m.estimatedTokens);
    if (cost > room || recent.length >= 12) break;
    recent.insertAll(0, pair);
    room -= cost;
    tokens += cost;
    start -= 2;
  }
  final messages = <ModelMessage>[];
  if (start > 0) {
    final tail = math.max(1, start - 8);
    final indices = [0, for (var i = tail; i < start; i++) i];
    final lines = <String>[];
    var left = math.min(600, budget - tokens) - 32;
    for (final i in indices) {
      final line = history[i];
      final summary = '${line.role}: ${excerpt(line.contextText, 100)}';
      final n = estimateTokens(summary) + 2;
      if (n <= left) {
        lines.add(summary);
        left -= n;
      }
    }
    if (lines.isNotEmpty) {
      final m = ModelMessage(
        'user',
        'Earlier conversation excerpts:\n${lines.join('\n')}',
      );
      messages.add(m);
      tokens += m.estimatedTokens;
    }
  }
  return (
    messages: [...messages, ...recent, ...turn],
    tokens: tokens,
    compressed: start + shortenedTools,
  );
}

Json? responseObject(String value) {
  var text = value.trim();
  if (text.startsWith('```')) {
    text = text
        .replaceFirst(RegExp(r'^```(?:json)?\s*', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\s*```$'), '');
  }
  if (!text.startsWith('{')) return null;
  try {
    final data = jsonDecode(text);
    return data is Json ? data : null;
  } on FormatException {
    return null;
  }
}
