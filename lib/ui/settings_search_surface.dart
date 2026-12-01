part of 'settings_page.dart';

class _SettingsSearchSurface extends StatefulWidget {
  const _SettingsSearchSurface({
    required this.overview,
    required this.categoryHome,
  });
  final _SettingsOverview overview;
  final Widget categoryHome;

  @override
  State<_SettingsSearchSurface> createState() => _SettingsSearchSurfaceState();
}

class _SettingsSearchSurfaceState extends State<_SettingsSearchSurface> {
  final _controller = TextEditingController();
  LocalHistoryEntry? _history;
  bool _disposing = false;
  bool _searchAtRoot = false;

  void _onChanged(String text) {
    if (text.trim().isNotEmpty && _history == null) {
      final route = ModalRoute.of(context);
      if (route != null) {
        // A search can be dismissed with Back but it isn't a detail page.
        // Keep the search field in place when the root gains local history.
        _searchAtRoot = !Navigator.of(context).canPop();
        _history = LocalHistoryEntry(
          impliesAppBarDismissal: false,
          onRemove: () {
            _history = null;
            if (_disposing || !mounted || _controller.text.trim().isEmpty) {
              return;
            }
            _controller.clear();
            setState(() {});
          },
        );
        route.addLocalHistoryEntry(_history!);
      }
    } else if (text.trim().isEmpty) {
      _history?.remove();
    }
    setState(() {});
  }

  void _clear() {
    _controller.clear();
    _onChanged('');
  }

  @override
  void dispose() {
    _disposing = true;
    _history?.remove();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final overview = widget.overview;
    final category = overview.category;
    final compact = compactBrowsePresentation(context);
    final inset = pageInset(context);
    final search = _controller.text.trim();
    final landing = overview.categorized && search.isEmpty;
    final subtitle = category != null
        ? category.detail
        : overview.categorized
        ? (compact ? '按分类整理常用选项，减少滚动和查找。' : null) // i18n:key
        : '外观、界面和账户。'; // i18n:key
    return CallbackShortcuts(
      bindings: {
        if (search.isNotEmpty)
          const SingleActivator(LogicalKeyboardKey.escape): _clear,
      },
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: overview.categorized && !compact ? 980 : 760,
          ),
          child: ListView(
            key: PageStorageKey(category?.name ?? 'settings-overview-scroll'),
            padding: EdgeInsets.fromLTRB(
              inset,
              _settingsBodyTopPadding(
                context,
                _settingsTopInset(context, overview.topInset),
                atRoot: _history != null && _searchAtRoot,
              ),
              inset,
              36 + MediaQuery.paddingOf(context).bottom,
            ),
            children: [
              Column(
                children: [
                  ApplePageTitle(
                    title: category?.label ?? '设置',
                    subtitle: subtitle,
                    padding: const EdgeInsets.fromLTRB(0, 12, 0, 20),
                  ),
                  if (category == null)
                    Padding(
                      padding: EdgeInsets.only(bottom: landing ? 12 : 0),
                      child: AppleSearchField(
                        key: const ValueKey('settings-search-field'),
                        clearButtonKey: const ValueKey('settings-search-clear'),
                        controller: _controller,
                        hintText: '搜索设置',
                        onChanged: _onChanged,
                      ),
                    ),
                  if (landing)
                    widget.categoryHome
                  else
                    AnimatedBuilder(
                      // Compact detail routes and filtered controls both need live
                      // values without depending on the shell to rebuild them.
                      animation: overview.state,
                      builder: (context, _) {
                        if (search.isEmpty) {
                          return Column(
                            children: overview._items(context, category),
                          );
                        }
                        final filter = SettingsSearchFilter(
                          context.strings,
                          search,
                        );
                        final matches = [
                          for (final group in _SettingsCategory.values)
                            ...filter
                                .within(group.label)
                                .select(
                                  context,
                                  overview._items(context, group),
                                ),
                        ];
                        return matches.isEmpty
                            ? const AppleEmptyState(
                                message: '未找到匹配的设置',
                                icon: Icons.search_off_rounded,
                              )
                            : Column(children: matches);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
