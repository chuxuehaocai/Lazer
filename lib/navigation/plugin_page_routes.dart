import 'dart:async';

import 'package:flutter/material.dart';

import '../animation/view_transitions.dart';
import '../player/now_playing_route.dart';
import '../plugins/plugin_page_navigation.dart';
import '../state/app_state.dart';
import '../ui/oobe_page.dart';
import '../ui/plugin_manager_page.dart';
import '../ui/settings_page.dart';
import '../widgets/settings_detail.dart';

/// Routes exposed by the main window to installed plugins and its Lua console.
class PluginPageRoutes extends NavigatorObserver
    implements PluginPageNavigation {
  PluginPageRoutes(this.state, {required this.showingWelcomeAtRoot});

  final AppState state;
  final bool Function() showingWelcomeAtRoot;
  final _opened = <Route<void>, PluginBuiltinPage>{};
  Route<dynamic>? _top;

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    _top = topRoute;
  }

  @override
  bool push(PluginBuiltinPage page) {
    final nav = navigator;
    final top = _top;
    if (nav == null || top is! PageRoute || !top.isCurrent) return false;
    if (_opened[top] == page ||
        (top.isFirst &&
            page == PluginBuiltinPage.oobe &&
            showingWelcomeAtRoot())) {
      return true;
    }
    final PageRoute<void> route;
    switch (page) {
      case PluginBuiltinPage.oobe:
        route = ApplePageRoute<void>(
          settings: const RouteSettings(name: '/oobe'),
          builder: (context) => OobePage(
            initialThemeMode: state.themeMode,
            onThemeModeChanged: state.setThemeMode,
            onFinished: () {
              final ownRoute = ModalRoute.of(context);
              if (ownRoute?.isCurrent == true) nav.pop();
            },
          ),
        );
      case PluginBuiltinPage.settings:
        route = ApplePageRoute<void>(
          settings: const RouteSettings(name: '/settings'),
          builder: (context) => SettingsDetailScaffold(
            title: '设置',
            child: AppSettingsPage(
              state: state,
              categorized: true,
              topInset: SettingsDetailScaffold.topInsetOf(context),
            ),
          ),
        );
      case PluginBuiltinPage.plugins:
        route = ApplePageRoute<void>(
          settings: const RouteSettings(name: '/plugins'),
          builder: (_) => PluginManagerPage(state: state),
        );
      case PluginBuiltinPage.nowPlaying:
        route = NowPlayingRoute(state: state);
    }
    _opened[route] = page;
    // Lua receives the result of opening the page while the route is visible.
    unawaited(nav.push<void>(route).then<void>((_) => _opened.remove(route)));
    return true;
  }

  @override
  Future<bool> pop() async {
    final nav = navigator;
    final top = _top;
    if (nav == null || top == null || !_opened.containsKey(top)) return false;
    if (!top.isCurrent || top.popDisposition != RoutePopDisposition.pop) {
      return false;
    }
    return nav.maybePop();
  }
}
