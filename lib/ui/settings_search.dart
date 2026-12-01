import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../widgets/apple_ui.dart';
import '../widgets/settings_choice.dart';
import '../widgets/settings_row.dart';
import '../widgets/spring_buttons.dart';

/// Controls with a custom renderer. Standard SettingsRow already carries both.
abstract interface class SettingsSearchLabel {
  String get label;
  String? get subtitle;
}

abstract interface class SettingsSearchHeading {
  String get label;
}

/// A section with its own model contributes only the controls it can render.
abstract interface class SettingsSearchSection {
  Widget? search(BuildContext context, SettingsSearchFilter filter);
}

/// Supplies terms for a self-contained control without replacing its callbacks.
class SettingsSearchItem extends StatelessWidget {
  const SettingsSearchItem(this.terms, {super.key, required this.child});
  final List<String> terms;
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// AppleListTile receives translated strings. Retain their sources for search.
Widget settingsSearchTile(
  BuildContext context, {
  Key? key,
  required String title,
  String? subtitle,
  Widget? leading,
  Widget? trailing,
  required VoidCallback onTap,
  List<String> keywords = const [],
}) => SettingsSearchItem(
  [title, ?subtitle, ...keywords],
  child: AppleListTile(
    key: key,
    padding: SettingsSpacing.rowPadding,
    minHeight: SettingsSpacing.rowMinHeight,
    title: context.tr(title),
    subtitle: subtitle == null ? null : context.tr(subtitle),
    leading: leading,
    trailing: trailing,
    onTap: onTap,
  ),
);

/// Filters the settings declarations before any widgets are mounted. Only
/// grouped cards/columns, rows, and explicit section contracts are inspected.
class SettingsSearchFilter {
  SettingsSearchFilter(this.strings, String query)
    : _words = query.trim().toLowerCase().split(RegExp(r'\s+')),
      _breadcrumb = '',
      _labels = {};

  SettingsSearchFilter._(
    this.strings,
    this._words,
    this._breadcrumb,
    this._labels,
  );

  final AppLocalizations strings;
  final List<String> _words;
  final String _breadcrumb;
  final Map<String, String> _labels;

  String _text(String source) => _labels.putIfAbsent(source, () {
    final translation = strings.text(source);
    return (translation == source ? source : '$source\n$translation')
        .toLowerCase();
  });

  SettingsSearchFilter within(String label) => SettingsSearchFilter._(
    strings,
    _words,
    '$_breadcrumb\n${_text(label)}',
    _labels,
  );

  bool matches(Iterable<String?> terms) {
    final text = StringBuffer(_breadcrumb);
    for (final term in terms) {
      if (term != null && term.isNotEmpty) text.write('\n${_text(term)}');
    }
    return _words.every(text.toString().contains);
  }

  List<Widget> select(BuildContext context, List<Widget> entries) {
    final result = <Widget>[];
    Widget? heading;
    Widget? gap;
    var filter = this;
    for (final entry in entries) {
      if (entry case SettingsSearchHeading(:final label)) {
        heading = entry;
        gap = null;
        filter = within(label);
      } else if (entry is SizedBox && entry.child == null) {
        gap = entry;
      } else {
        final match = filter._selectRow(context, entry);
        if (match == null) continue;
        if (heading != null) result.add(heading);
        if (gap != null && result.isNotEmpty) result.add(gap);
        result.add(match);
        heading = gap = null;
      }
    }
    return result;
  }

  Widget? _selectRow(BuildContext context, Widget entry) {
    switch (entry) {
      case SettingsSearchSection section:
        return section.search(context, this);
      case SettingsSearchItem(:final terms, :final child):
        return matches(terms) ? child : null;
      case SettingsSearchLabel(:final label, :final subtitle):
        return matches([label, subtitle]) ? entry : null;
      case SettingsRow(:final label, :final subtitle, :final trailing):
        return matches([label, subtitle, ..._controlText(trailing)])
            ? entry
            : null;
      case AppleGroupedCard():
        final child = _selectRow(context, entry.child);
        return child == null
            ? null
            : AppleGroupedCard(
                key: entry.key,
                margin: entry.margin,
                padding: entry.padding,
                color: entry.color,
                radius: entry.radius,
                child: child,
              );
      case Column():
        final children = select(context, entry.children);
        return children.isEmpty
            ? null
            : Column(
                key: entry.key,
                crossAxisAlignment: entry.crossAxisAlignment,
                mainAxisAlignment: entry.mainAxisAlignment,
                mainAxisSize: entry.mainAxisSize,
                children: children,
              );
      default:
        return null;
    }
  }

  // Option and action names (including unselected choices) are useful terms
  // too. Only read the controls' declarations; never open a menu or build it.
  static Iterable<String> _controlText(Widget? control) sync* {
    switch (control) {
      case TrText(:final data):
        yield data;
      case Text(data: final data?):
        yield data;
      case SettingsChoice<Object?>(:final items):
        for (final item in items) {
          yield* _controlText(item.child);
        }
      case Row(:final children) || Wrap(:final children):
        for (final child in children) {
          yield* _controlText(child);
        }
      case SizedBox(:final child):
        yield* _controlText(child);
      case KeyedSubtree(:final child) ||
          SpringTextButton(:final child) ||
          SpringFilledButton(:final child) ||
          SpringOutlinedButton(:final child):
        yield* _controlText(child);
    }
  }
}
