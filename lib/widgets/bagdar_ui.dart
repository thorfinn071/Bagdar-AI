import 'dart:async';

import 'package:flutter/material.dart';

import '../models/strings.dart';
import '../theme/bagdar_theme.dart';
import '../theme/bagdar_tokens.dart';

/// A scrollable product page that still places its actions near the bottom
/// when the content fits. Long labels and large type can scroll as one page.
class BagdarFlow extends StatelessWidget {
  final ScrollController? controller;
  final Widget content;
  final Widget? actions;

  const BagdarFlow({
    super.key,
    this.controller,
    required this.content,
    this.actions,
  });

  @override
  Widget build(BuildContext context) => SafeArea(
    child: LayoutBuilder(
      builder: (context, bounds) => SingleChildScrollView(
        controller: controller,
        padding: const EdgeInsets.all(BagdarSpacing.l),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: (bounds.maxHeight - 2 * BagdarSpacing.l).clamp(
                0.0,
                double.infinity,
              ),
              maxWidth: BagdarSpacing.contentMaxWidth,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                content,
                if (actions != null) ...[
                  const SizedBox(height: BagdarSpacing.xl),
                  actions!,
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class BagdarMark extends StatelessWidget {
  final double size;
  final IconData icon;

  const BagdarMark({
    super.key,
    this.size = 48,
    this.icon = Icons.center_focus_weak_rounded,
  });

  @override
  Widget build(BuildContext context) {
    final colors = BagdarTheme.colorsOf(context);
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: colors.surfaceSelected,
          border: Border.all(color: colors.accentPrimary),
          borderRadius: BorderRadius.circular(BagdarRadius.card),
        ),
        alignment: Alignment.center,
        child: Icon(icon, size: size * .52, color: colors.accentPrimary),
      ),
    );
  }
}

class BagdarStatusLine extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? detail;
  final Color? color;
  final bool announce;
  final bool header;

  const BagdarStatusLine({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
    this.color,
    this.announce = false,
    this.header = false,
  });

  @override
  Widget build(BuildContext context) {
    final colors = BagdarTheme.colorsOf(context);
    final type = Theme.of(context).textTheme;
    return Semantics(
      container: true,
      liveRegion: announce,
      header: header,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(icon, color: color ?? colors.accentPrimary),
          ),
          const SizedBox(width: BagdarSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: type.titleSmall?.copyWith(color: color)),
                if (detail != null) ...[
                  const SizedBox(height: BagdarSpacing.xs),
                  Text(detail!, style: type.bodyMedium),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The one Back control used by every product page: an arrow with a
/// visible word, so the action is clear without relying on the icon alone.
class BagdarBackButton extends StatelessWidget {
  final VoidCallback? onPressed;

  /// Defaults to the app-wide "Back" string.
  final String? label;

  const BagdarBackButton({super.key, required this.onPressed, this.label});

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      minimumSize: const Size(48, 48),
      padding: const EdgeInsets.symmetric(horizontal: BagdarSpacing.s),
    ),
    icon: const Icon(Icons.arrow_back_rounded, size: 22),
    label: Text(label ?? S.get('ui_back')),
  );
}

/// Shared readable column. The heading scrolls with the content so large
/// system text never competes with a fixed-height toolbar.
class BagdarPage extends StatelessWidget {
  final String title;
  final String? subtitle;
  final List<Widget> children;
  final List<Widget> actions;
  const BagdarPage({
    super.key,
    required this.title,
    this.subtitle,
    required this.children,
    this.actions = const [],
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(BagdarSpacing.l),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: BagdarSpacing.contentMaxWidth,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: BagdarBackButton(
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                    ),
                    ...actions,
                  ],
                ),
                const SizedBox(height: BagdarSpacing.l),
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.headlineLarge,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: BagdarSpacing.s),
                  Text(subtitle!, style: Theme.of(context).textTheme.bodySmall),
                ],
                const SizedBox(height: BagdarSpacing.l),
                ...children,
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Opaque, bordered surface shared by forms and controls over video.
class BagdarCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  const BagdarCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(BagdarSpacing.m),
  });

  @override
  Widget build(BuildContext context) => Material(
    color: BagdarTheme.colorsOf(context).surfaceElevated,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(BagdarRadius.card),
      side: BorderSide(color: BagdarTheme.colorsOf(context).divider),
    ),
    clipBehavior: Clip.antiAlias,
    child: Padding(padding: padding, child: child),
  );
}

/// A single-choice list: one full-width row per option with a radio mark,
/// so the set reads the same on every screen and at any text size. Each
/// option is one screen-reader stop that reads as a radio option of a group
/// ("checked" / "not checked") rather than as an independent button. Option
/// labels can carry their own locale, so a language name is spoken in that
/// language.
class BagdarChoiceGroup<T> extends StatelessWidget {
  final Map<T, String> labels;
  final T selected;
  final Future<void> Function(T) onChanged;
  final bool enabled;
  final Locale Function(T)? itemLocale;

  const BagdarChoiceGroup({
    super.key,
    required this.labels,
    required this.selected,
    required this.onChanged,
    this.enabled = true,
    this.itemLocale,
  });

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final (index, entry) in labels.entries.indexed) ...[
        if (index > 0) const SizedBox(height: BagdarSpacing.s),
        Semantics(
          container: true,
          inMutuallyExclusiveGroup: true,
          checked: entry.key == selected,
          enabled: enabled,
          label: entry.value,
          localeForSubtree: itemLocale?.call(entry.key),
          onTap: enabled && entry.key != selected
              ? () => unawaited(onChanged(entry.key))
              : null,
          child: ExcludeSemantics(
            child: _ChoiceRow(
              label: entry.value,
              selected: entry.key == selected,
              onTap: enabled && entry.key != selected
                  ? () => unawaited(onChanged(entry.key))
                  : null,
              enabled: enabled,
            ),
          ),
        ),
      ],
    ],
  );
}

class _ChoiceRow extends StatelessWidget {
  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback? onTap;

  const _ChoiceRow({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colors = BagdarTheme.colorsOf(context);
    final type = Theme.of(context).textTheme;
    final foreground = enabled ? colors.textPrimary : colors.textSecondary;
    // Selection is shown by the filled radio mark, a heavier accent edge and
    // bold text, never by colour alone.
    return Material(
      color: selected ? colors.surfaceSelected : colors.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(BagdarRadius.control),
        side: selected
            ? BorderSide(color: colors.accentPrimary, width: BagdarBorders.thin)
            : BorderSide(color: colors.divider),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: BagdarSpacing.m,
              vertical: BagdarSpacing.s,
            ),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: selected && enabled
                      ? colors.accentPrimary
                      : colors.textSecondary,
                ),
                const SizedBox(width: BagdarSpacing.m),
                Expanded(
                  child: Text(
                    label,
                    style: type.bodyLarge?.copyWith(
                      color: foreground,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
