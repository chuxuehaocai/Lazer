import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../l10n/app_localizations.dart';
import '../state/app_state.dart';
import 'credential.dart';
import 'model.dart';

Future<void> showRitsuSettings(BuildContext context, AppState state) =>
    showDialog<void>(
      context: context,
      builder: (_) => _ModelDialog(state: state),
    );

class _ModelDialog extends StatefulWidget {
  const _ModelDialog({required this.state});
  final AppState state;
  @override
  State<_ModelDialog> createState() => _ModelDialogState();
}

class _ModelDialogState extends State<_ModelDialog> {
  late final original = widget.state.ritsuConfig;
  late final endpoint = TextEditingController(text: original.endpoint);
  late final model = TextEditingController(text: original.model);
  late final window = TextEditingController(text: original.window.toString());
  final secret = TextEditingController();
  late var protocol = original.protocol;
  bool busy = true;
  bool _savedCredential = false;
  void _clearSavedCredential() {
    if (!_savedCredential) return;
    secret.clear();
    _savedCredential = false;
  }

  String? error;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      if (original.ready) {
        final key = await readRitsuKey(original.credentialId);
        if (mounted) {
          secret.text = key;
          _savedCredential = key.isNotEmpty;
        }
      }
    } catch (_) {
      error = '模型密钥读取失败。'; // i18n:key
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  void dispose() {
    endpoint.dispose();
    model.dispose();
    window.dispose();
    secret.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final limit = int.tryParse(window.text);
    if (limit == null || limit < 4096 || limit > 2000000) {
      setState(() => error = '上下文窗口须在 4096 到 2000000 之间。'); // i18n:key
      return;
    }
    final config = RitsuConfig(
      endpoint: endpoint.text.trim(),
      model: model.text.trim(),
      window: limit,
      protocol: protocol,
    );
    if (!config.ready) {
      setState(() => error = '请先配置模型端点和模型名称。');
      return;
    }
    setState(() => busy = true);
    try {
      await widget.state.configureRitsu(config, secret.text.trim());
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          error = '模型配置保存失败。';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const TrText('Ritsu 模型设置'),
    content: SizedBox(
      width: 440,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<RitsuProtocol>(
              initialValue: protocol,
              decoration: InputDecoration(labelText: context.tr('API 协议')),
              items: const [
                DropdownMenuItem(
                  value: RitsuProtocol.openAI,
                  child: Text('OpenAI Chat Completions'),
                ),
                DropdownMenuItem(
                  value: RitsuProtocol.anthropic,
                  child: Text('Anthropic Messages'),
                ),
              ],
              onChanged: busy
                  ? null
                  : (v) {
                      if (v != null && v != protocol) {
                        setState(() {
                          protocol = v;
                          _clearSavedCredential();
                        });
                      }
                    },
            ),
            TextField(
              controller: endpoint,
              enabled: !busy,
              onChanged: (_) => _clearSavedCredential(),
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: context.tr('API 端点'),
                helperText: context.tr('可填完整请求地址。自定义基础路径以 / 结尾。'),
                helperMaxLines: 2,
                hintText: protocol == RitsuProtocol.openAI
                    ? 'https://api.openai.com/v1'
                    : 'https://api.anthropic.com/v1',
              ),
            ),
            TextField(
              controller: model,
              enabled: !busy,
              autocorrect: false,
              decoration: InputDecoration(labelText: context.tr('模型名称')),
            ),
            TextField(
              controller: secret,
              onChanged: (_) => _savedCredential = false,
              enabled: !busy,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: 'API Key',
                helperText: kIsWeb ? context.tr('网页端密钥仅在本次会话保留。') : null,
              ),
            ),
            TextField(
              controller: window,
              enabled: !busy,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: context.tr('上下文窗口（token）'),
              ),
            ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: TrText(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const TrText('取消'),
      ),
      FilledButton(onPressed: busy ? null : _save, child: const TrText('保存')),
    ],
  );
}
