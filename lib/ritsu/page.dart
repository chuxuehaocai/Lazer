import 'dart:async';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import '../data/models.dart';
import '../data/track_platform.dart';
import '../l10n/app_localizations.dart';
import '../state/app_state.dart';
import 'controller.dart';
import 'conversation.dart';
import 'model.dart';
import 'settings.dart';
import 'plugin_workbench.dart';

class RitsuPage extends StatefulWidget {
  const RitsuPage({
    super.key,
    required this.agent,
    required this.state,
    this.topInset = 0,
  });
  final RitsuController agent;
  final AppState state;
  final double topInset;
  @override
  State<RitsuPage> createState() => _RitsuPageState();
}

class _RitsuPageState extends State<RitsuPage> {
  final input = TextEditingController();
  final scroll = ScrollController();
  RitsuAttachment? attachment;
  bool daily = false, picking = false;
  String? pending;
  RitsuFailure? error;
  DateTime today = DateTime.now();
  Timer? midnight;
  RitsuController get agent => widget.agent;
  RitsuChat? get displayed =>
      daily ? agent.chats[agent.dailyId(today)] : agent.chat;
  @override
  void initState() {
    super.initState();
    _scheduleDate();
  }

  void _scheduleDate() {
    final now = DateTime.now();
    midnight = Timer(
      DateTime(now.year, now.month, now.day + 1).difference(now),
      () {
        if (!mounted) return;
        setState(() => today = DateTime.now());
        _scheduleDate();
      },
    );
  }

  @override
  void dispose() {
    midnight?.cancel();
    input.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> _work(Future<void> Function() work) async {
    setState(() => error = null);
    try {
      await work();
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is RitsuFailure
              ? e
              : const RitsuFailure('请求失败，请检查模型和音乐源连接。'),
        );
      }
    }
  }

  Future<void> _send() async {
    final prompt = input.text.trim(), file = attachment;
    if (agent.busy || pending != null || (prompt.isEmpty && file == null)) {
      return;
    }
    setState(() => pending = prompt.isEmpty ? file!.name : prompt);
    await _work(() async {
      await agent.send(prompt, file);
      if (!mounted) return;
      input.clear();
      setState(() => attachment = null);
      if (scroll.hasClients) scroll.jumpTo(0);
    });
    if (mounted) setState(() => pending = null);
  }

  Future<void> _attach() async {
    setState(() => picking = true);
    await _work(() async {
      final file = await openFile();
      if (file == null || !mounted) return;
      final data = await RitsuAttachment.read(file);
      if (mounted) setState(() => attachment = data);
    });
    if (mounted) setState(() => picking = false);
  }

  Future<void> _history() async {
    final id = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const TrText('历史聊天'),
        children: [
          if (agent.history.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: TrText('暂无聊天记录。'),
            ),
          for (final c in agent.history)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, c.id),
              child: Text(
                c.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
    if (id != null && mounted) _choose(id);
  }

  void _choose(String? id) {
    agent.select(id);
    setState(() {
      daily = false;
      error = null;
      attachment = null;
      input.clear();
    });
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void _usage() {
    final u = displayed?.usage ?? ChatUsage();
    String reported(int value, int missing) =>
        u.calls == 0 || missing == u.calls
        ? '—'
        : missing == 0
        ? '$value'
        : '≥ $value';
    Widget metric(String label, String value) => Text('$label   $value');
    final rate = u.cacheDenominator == 0
        ? '—'
        : '${(100 * u.cached / u.cacheDenominator).toStringAsFixed(1)}%';
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const TrText('Token 用量'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            metric(context.tr('累计输入'), reported(u.input, u.missingInput)),
            metric(context.tr('累计输出'), reported(u.output, u.missingOutput)),
            metric(context.tr('输入缓存命中率'), rate),
            const Divider(),
            Text(context.tr('最近一次请求的上下文')),
            Text(
              u.calls == 0
                  ? '—'
                  : '${u.estimated ? '≈ ' : ''}${u.context} / ${u.window}   (${(100 * u.context / u.window).toStringAsFixed(1)}%)',
            ),
            if (u.window > 0)
              LinearProgressIndicator(
                value: (u.context / u.window).clamp(0.0, 1.0),
              ),
            const SizedBox(height: 8),
            metric(context.tr('已压缩消息'), '${u.compressed}'),
            const SizedBox(height: 8),
            const TrText('— 表示模型未报告数据。'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const TrText('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _daily() async {
    setState(() {
      today = DateTime.now();
      daily = true;
    });
    await _work(() => agent.daily(today));
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: agent,
    builder: (context, _) {
      final blocked = agent.busy || !agent.loaded || picking || pending != null;
      final colors = Theme.of(context).colorScheme;
      final chat = displayed;
      return SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, widget.topInset + 8, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Ritsu',
                          style: Theme.of(context).textTheme.headlineSmall,
                        ),
                      ),
                      IconButton(
                        tooltip: context.tr('插件工作台'),
                        onPressed: blocked
                            ? null
                            : () => Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => RitsuWorkbench(agent: agent),
                                ),
                              ),
                        icon: const Icon(Icons.code),
                      ),
                      IconButton(
                        tooltip: context.tr('新建聊天'),
                        onPressed: blocked ? null : () => _choose(null),
                        icon: const Icon(Icons.add_comment_outlined),
                      ),
                      IconButton(
                        tooltip: context.tr('历史聊天'),
                        onPressed: blocked ? null : _history,
                        icon: const Icon(Icons.history),
                      ),
                      IconButton(
                        tooltip: context.tr('Token 用量'),
                        onPressed: _usage,
                        icon: const Icon(Icons.data_usage),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        selected: !daily,
                        showCheckmark: false,
                        label: const TrText('聊天'),
                        onSelected: blocked
                            ? null
                            : (_) => setState(() {
                                daily = false;
                                error = null;
                              }),
                      ),
                      ChoiceChip(
                        selected: daily,
                        showCheckmark: false,
                        label: const TrText('每日推荐'),
                        onSelected: blocked || !agent.config.ready
                            ? null
                            : (_) => _daily(),
                      ),
                    ],
                  ),
                  if (!agent.config.ready)
                    Expanded(
                      child: Center(
                        child: FilledButton.tonalIcon(
                          onPressed: () =>
                              showRitsuSettings(context, widget.state),
                          icon: const Icon(Icons.tune),
                          label: const TrText('配置模型'),
                        ),
                      ),
                    )
                  else if (!agent.loaded)
                    const Expanded(
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (daily)
                    Expanded(child: _dailyView(chat))
                  else if ((chat?.lines.isEmpty ?? true) && pending == null)
                    Expanded(
                      child: Center(
                        child: TrText(
                          '聊聊音乐，或让我帮你找首歌。',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    )
                  else
                    Expanded(
                      child: ListView.builder(
                        controller: scroll,
                        reverse: true,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        itemCount:
                            (chat?.lines.length ?? 0) +
                            (pending == null ? 0 : 1),
                        itemBuilder: (context, index) {
                          if (pending != null && index == 0) {
                            return _bubble(
                              ChatLine(
                                'user',
                                pending!,
                                filename: attachment?.name,
                              ),
                            );
                          }
                          final lines = chat!.lines;
                          return _bubble(
                            lines[lines.length -
                                1 -
                                index +
                                (pending == null ? 0 : 1)],
                          );
                        },
                      ),
                    ),
                  if (agent.busy) const LinearProgressIndicator(),
                  if (error case final err?)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        '${context.tr(err.message)} ${err.detail}'.trim(),
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  if (!daily && agent.config.ready) ...[
                    if (attachment case final file?)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: InputChip(
                          label: Text(
                            file.name,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onDeleted: blocked
                              ? null
                              : () => setState(() => attachment = null),
                        ),
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        IconButton(
                          tooltip: context.tr('添加文本、图片或 PDF'),
                          onPressed: blocked ? null : _attach,
                          icon: const Icon(Icons.attach_file),
                        ),
                        Expanded(
                          child: TextField(
                            controller: input,
                            enabled: !blocked,
                            minLines: 1,
                            maxLines: 4,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _send(),
                            decoration: InputDecoration(
                              hintText: context.tr('给 Ritsu 发消息'),
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                        IconButton.filled(
                          tooltip: context.tr('发送'),
                          onPressed: blocked ? null : _send,
                          icon: const Icon(Icons.arrow_upward),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _bubble(ChatLine line) {
    final user = line.role == 'user';
    final colors = Theme.of(context).colorScheme;
    return Align(
      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 640),
        margin: const EdgeInsets.symmetric(vertical: 5),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        decoration: BoxDecoration(
          color: user ? colors.primaryContainer : colors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (line.filename != null) Text('📎 ${line.filename}'),
            if (line.text.isNotEmpty) SelectableText(line.text),
            for (var i = 0; i < line.songs.length; i++) _song(line.songs, i),
          ],
        ),
      ),
    );
  }

  Widget _song(List<Track> songs, int i) {
    final t = songs[i];
    final label = trackPlatformLabel(
      trackPlatform(t),
      widget.state.musicProviderNames,
    );
    return Material(
      type: MaterialType.transparency,
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.play_circle_outline),
        title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          '${t.artist} · ${context.tr(label)}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        onTap: () => widget.state.playQueue(songs, startIndex: i),
      ),
    );
  }

  Widget _dailyView(RitsuChat? chat) {
    final songs = chat?.lines.lastOrNull?.songs ?? <Track>[];
    if (songs.isEmpty) {
      return Center(
        child: agent.busy
            ? const CircularProgressIndicator()
            : FilledButton.tonal(
                onPressed: _daily,
                child: const TrText('生成今日推荐'),
              ),
      );
    }
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 12),
      children: [
        Row(
          children: [
            Expanded(child: Text(RitsuController.day(today))),
            TextButton.icon(
              onPressed: () => widget.state.playQueue(songs),
              icon: const Icon(Icons.play_arrow),
              label: const TrText('播放全部'),
            ),
          ],
        ),
        for (var i = 0; i < songs.length; i++) _song(songs, i),
      ],
    );
  }
}
