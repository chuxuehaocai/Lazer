import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../plugins/plugin_market.dart';
import '../state/app_state.dart';
import '../updates/release_version.dart';
import '../diagnostics/build_info.dart';
import '../widgets/apple_ui.dart';
import '../widgets/accessible_controls.dart';
import '../widgets/build_safe_state.dart';
import '../widgets/settings_detail.dart';
import '../widgets/spring_buttons.dart';
import '../widgets/window_chrome.dart';

String _errorText(Object error) =>
    error is FormatException ? error.message : '$error';

/// Whether the market offers a newer build than the one installed.
///
/// Both sides come from plugin manifests, which are user-supplied: a version that
/// is not semver must report "no update" rather than take the page down. The row
/// used to force-unwrap both parses, so one odd version string anywhere in the
/// installed set blanked the whole market.
@visibleForTesting
bool pluginUpdateAvailable({required String candidate, required String current}) {
  final released = ReleaseVersion.parse(candidate);
  final present = ReleaseVersion.parse(current);
  if (released == null || present == null) return false;
  return released.compareTo(present) > 0;
}

class PluginMarketPage extends StatelessWidget {
  const PluginMarketPage({super.key, required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => PluginMarketView(state: state);
}

class PluginMarketView extends StatefulWidget {
  const PluginMarketView({super.key, required this.state, this.market});
  final AppState state;
  final PluginMarket? market;
  @override
  State<PluginMarketView> createState() => _PluginMarketViewState();
}

class _PluginMarketViewState extends State<PluginMarketView>
    with BuildSafeState<PluginMarketView> {
  // Downloads and the source catalogue belong to the app, not to one visit.
  // Creating a client per visit also left every old client's pool open.
  PluginMarket get market => widget.market ?? widget.state.pluginMarket;
  String _query = '';
  @override
  void initState() {
    super.initState();
    unawaited(market.restore());
  }

  @override
  void didUpdateWidget(covariant PluginMarketView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.market ?? oldWidget.state.pluginMarket;
    if (previous != market) unawaited(market.restore());
  }

  Future<void> _editSource() async {
    final owner = market;
    var source = owner.source;
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('插件源')),
        content: TextFormField(
          initialValue: source,
          autofocus: true,
          onChanged: (value) => source = value,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(hintText: defaultPluginSource),
        ),
        actions: [
          TextButton(
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus(
                disposition: UnfocusDisposition.scope,
              );
              Navigator.pop(context);
            },
            child: Text(context.tr('取消')),
          ),
          TextButton(
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus(
                disposition: UnfocusDisposition.scope,
              );
              Navigator.pop(context, source);
            },
            child: Text(context.tr('保存')),
          ),
        ],
      ),
    );
    // On Android the dialog can finish its route transition before the text
    // input connection receives the focus loss. Unfocus again on the caller's
    // route so saving a plugin source never leaves the IME on screen.
    FocusManager.instance.primaryFocus?.unfocus(
      disposition: UnfocusDisposition.scope,
    );
    if (value == null || !mounted || owner != market) return;
    try {
      await owner.setSource(value);
    } catch (error) {
      if (mounted && owner == market) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.tr(_errorText(error)))));
      }
    }
  }

  /// The notifiers this page follows, while it is the page on screen.
  ///
  /// A subview stays mounted while another page of the settings host covers it,
  /// and the host mutes its tickers for exactly that time. Following the
  /// catalogue from behind another page kept rebuilding a page nobody can see,
  /// and every rebuild pushes an accessibility update to the platform — the one
  /// thing the Windows bridge answers on its own thread. Read [TickerMode] so
  /// this page rebuilds with current data the moment it comes back.
  Listenable _reports(BuildContext context) =>
      TickerMode.valuesOf(context).enabled
      ? Listenable.merge([market, widget.state.pluginManager])
      : Listenable.merge(const []);

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _reports(context),
    builder: (context, _) {
      final locale = Localizations.localeOf(context).toLanguageTag();
      final entries = market.plugins
          .where(
            (plugin) =>
                '${plugin.localized(plugin.name, locale)} ${plugin.localized(plugin.summary, locale)} ${plugin.author} ${plugin.id}'
                    .toLowerCase()
                    .contains(_query.toLowerCase()),
          )
          .toList();
      // The capsule paints its command row through its own overlay portal, and a
      // Tooltip opens a second portal inside that one: hovering used to trip the
      // overlay theater's depth assertion. Only the capsule needs the label on
      // the Semantics node instead; a route or compact header keeps the bubble.
      final bool capsule =
          WindowChromeScope.maybeLayoutOf(context)?.inline == true;
      return SettingsDetailScaffold(
        title: context.tr('插件市场'),
        actions: [
          AccessibleIconButton(
            tooltip: capsule ? null : '插件源',
            semanticLabel: capsule ? '插件源' : null,
            onPressed: _editSource,
            icon: const Icon(Icons.dns_outlined),
          ),
          AccessibleIconButton(
            tooltip: capsule ? null : '刷新',
            semanticLabel: capsule ? '刷新' : null,
            onPressed: market.loading ? null : market.refresh,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            20,
            8 + SettingsDetailScaffold.topInsetOf(context),
            20,
            32,
          ),
          children: [
            // The same air above the title as every settings category page:
            // 8 from the list plus 12 from the title itself.
            ApplePageTitle(
              title: '插件市场',
              subtitle: market.plugins.isEmpty
                  ? '从插件源安装新的音乐平台'
                  : '${market.plugins.length} 个可用插件',
              padding: const EdgeInsets.fromLTRB(0, 12, 0, 16),
            ),
            TextField(
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search_rounded),
                hintText: context.tr('搜索插件'),
              ),
              onChanged: (value) => setState(() => _query = value),
            ),
            if (market.loading) const LinearProgressIndicator(),
            if (market.error case final error?)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Text(context.tr(error)),
              ),
            if (!market.loading && entries.isEmpty)
              AppleEmptyState(
                message: market.plugins.isEmpty ? '插件源暂时没有可用插件' : '没有匹配的插件',
                icon: Icons.extension_outlined,
              ),
            for (final plugin in entries) ...[
              const SizedBox(height: 12),
              _entry(context, plugin, locale),
            ],
          ],
        ),
      );
    },
  );

  Widget _entry(BuildContext context, MarketPlugin plugin, String locale) {
    final installed = widget.state.pluginManager.plugins
        .where((entry) => entry.manifest.id == plugin.id)
        .firstOrNull;
    final incompatible = plugin.incompatibility(
      defaultTargetPlatform.name.toLowerCase(),
      BuildInfo.version,
    );
    final update =
        installed != null &&
        pluginUpdateAvailable(
          candidate: plugin.version,
          current: installed.manifest.version,
        );
    final downloading = market.installing == plugin.id;
    final busy = market.installing != null || widget.state.pluginManager.busy;
    return AppleGroupedCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              plugin.localized(plugin.name, locale),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text('${plugin.author} · v${plugin.version}'),
            const SizedBox(height: 8),
            Text(plugin.localized(plugin.summary, locale)),
            const SizedBox(height: 12),
            if (downloading) ...[
              LinearProgressIndicator(value: market.progress),
              SpringTextButton(
                onPressed: widget.state.pluginManager.busy
                    ? null
                    : market.cancelDownload,
                child: Text(context.tr('取消下载')),
              ),
            ] else
              SpringFilledButton(
                onPressed:
                    incompatible != null || busy || installed != null && !update
                    ? null
                    : () => market.install(plugin),
                child: Text(
                  context.tr(
                    incompatible ??
                        (installed == null
                            ? '安装'
                            : update
                            ? '更新'
                            : '已安装'),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
