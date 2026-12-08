import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'package:mulit_ai_flutter/core/app_preferences.dart';
import 'package:mulit_ai_flutter/core/app_platform.dart';
import 'package:mulit_ai_flutter/i18n/strings.dart';

/// Phone routes keep Cupertino transitions; desktop pages change immediately.
PageRoute<T> appPageRoute<T>({required WidgetBuilder builder}) => isDesktopApp
    ? PageRouteBuilder<T>(
        pageBuilder: (context, _, _) =>
            DesktopDetailFrame(child: builder(context)),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      )
    : CupertinoPageRoute<T>(builder: builder);

/// Desktop detail pages stay inside the right pane with a readable content width.
class DesktopDetailFrame extends StatelessWidget {
  const DesktopDetailFrame({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: IosColors.background,
    child: Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: child,
      ),
    ),
  );
}

/// Desktop choices are centered and do not slide in from the phone's bottom edge.
Future<T?> showAppModalPopup<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  // Custom popup surfaces do not supply a default text style.
  Widget buildPopup(BuildContext context) => DefaultTextStyle(
    style: CupertinoTheme.of(context).textTheme.textStyle,
    child: Builder(builder: builder),
  );

  if (!isDesktopApp) {
    return showCupertinoModalPopup<T>(context: context, builder: buildPopup);
  }
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black54,
    transitionDuration: Duration.zero,
    pageBuilder: (context, _, _) => Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 560,
          maxHeight: MediaQuery.sizeOf(context).height - 48,
        ),
        child: buildPopup(context),
      ),
    ),
  );
}

void showIosNotice(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        T(message),
        textAlign: TextAlign.center,
        style: TextStyle(color: IosColors.background),
      ),
      behavior: SnackBarBehavior.floating,
      backgroundColor: IosColors.label,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      duration: const Duration(seconds: 2),
    ),
  );
}

abstract final class IosColors {
  static bool get _dark => AppPreferences.instance.dark;
  static bool get wechat => AppPreferences.instance.skin == AppSkin.wechat;
  static Color get background => wechat
      ? (_dark ? const Color(0xFF111111) : const Color(0xFFEDEDED))
      : (_dark ? const Color(0xFF000000) : const Color(0xFFF2F2F7));
  static Color get surface =>
      _dark ? const Color(0xFF1C1C1E) : const Color(0xFFFFFFFF);
  static Color get blue {
    final skin = AppPreferences.instance.skin;
    if (!_dark) return skin.accent;
    return switch (skin) {
      AppSkin.blue => const Color(0xFF0A84FF),
      AppSkin.teal => const Color(0xFF38C8B5),
      AppSkin.wechat => const Color(0xFF07C160),
      AppSkin.violet => const Color(0xFFAF8DF5),
    };
  }

  static Color get label =>
      _dark ? const Color(0xFFF5F5F7) : const Color(0xFF1C1C1E);
  static Color get secondary =>
      _dark ? const Color(0xFFAEAEB2) : const Color(0xFF8E8E93);
  static Color get separator =>
      _dark ? const Color(0xFF38383A) : const Color(0xFFE5E5EA);
  static Color get assistant =>
      _dark ? const Color(0xFF2C2C2E) : const Color(0xFFE9E9EB);
  static Color get chatChrome => wechat
      ? (_dark ? const Color(0xFF1E1E1E) : const Color(0xFFF7F7F7))
      : surface;
  static Color get assistantBubble => wechat ? surface : assistant;
  static Color get userBubble => wechat
      ? (_dark ? const Color(0xFF2C8C49) : const Color(0xFF95EC69))
      : Color.alphaBlend(
          blue.withValues(alpha: _dark ? .24 : .14),
          _dark ? assistant : surface,
        );
  static Color get userBubbleText => wechat
      ? (_dark ? const Color(0xFFFFFFFF) : const Color(0xFF111111))
      : label;
  static Color get destructive =>
      _dark ? const Color(0xFFFF453A) : const Color(0xFFFF3B30);
  static Color get onAccent =>
      _dark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
  static Color get errorSurface =>
      _dark ? const Color(0xFF3D2223) : const Color(0xFFFFE9E8);
}

const desktopToolbarHeight = 64.0;

AppBar iosAppBar({
  required String title,
  Widget? titleWidget,
  Widget? leading,
  List<Widget>? actions,
  Color? backgroundColor,
}) => AppBar(
  title:
      titleWidget ??
      Text(T(title), maxLines: 1, overflow: TextOverflow.ellipsis),
  centerTitle: !isDesktopApp,
  leading: leading,
  leadingWidth: leading == null ? null : (isDesktopApp ? 56 : 90),
  actions: actions,
  backgroundColor: backgroundColor ?? IosColors.surface,
  foregroundColor: IosColors.label,
  elevation: 0,
  scrolledUnderElevation: 0,
  toolbarHeight: isDesktopApp ? desktopToolbarHeight : 54,
  titleTextStyle: TextStyle(
    color: IosColors.label,
    fontSize: isDesktopApp ? 21 : 17,
    fontWeight: FontWeight.w600,
  ),
  shape: Border(bottom: BorderSide(color: IosColors.separator, width: .5)),
);

class IosChatBubble extends StatelessWidget {
  const IosChatBubble({super.key, required this.user, required this.child});

  final bool user;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final color = user ? IosColors.userBubble : IosColors.assistantBubble;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned(
          top: 16,
          left: user ? null : -3,
          right: user ? -3 : null,
          child: Transform.rotate(
            angle: math.pi / 4,
            child: ColoredBox(
              color: color,
              child: const SizedBox(width: 8, height: 8),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 11, 14, 9),
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(6),
          ),
          child: child,
        ),
      ],
    );
  }
}

class IosNavButton extends StatelessWidget {
  const IosNavButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.label,
    this.tooltip,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? label;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final color = onPressed == null ? IosColors.secondary : IosColors.blue;
    final button = CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      minimumSize: const Size(44, 44),
      onPressed: onPressed,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 23, color: color),
          if (label != null) ...[
            const SizedBox(width: 3),
            Text(label!, style: TextStyle(color: color, fontSize: 16)),
          ],
        ],
      ),
    );
    return tooltip == null
        ? button
        : Tooltip(message: T(tooltip!), child: button);
  }
}

class IosSlider extends StatelessWidget {
  const IosSlider({
    super.key,
    required this.value,
    required this.max,
    required this.onChanged,
    required this.label,
    this.divisions,
    this.onChangeStart,
    this.onChangeEnd,
  });

  final double value;
  final double max;
  final int? divisions;
  final String label;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeStart;
  final ValueChanged<double>? onChangeEnd;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    onTapUp: (details) {
      // Match the Cupertino slider's track and thumb spacing.
      const inset = 22.0;
      final width = math.max(1.0, context.size!.width - inset * 2);
      final fraction = ((details.localPosition.dx - inset) / width).clamp(
        0.0,
        1.0,
      );
      final position = Directionality.of(context) == TextDirection.rtl
          ? 1 - fraction
          : fraction;
      final steps = divisions;
      final next =
          max * (steps == null ? position : (position * steps).round() / steps);
      onChangeStart?.call(value);
      onChanged(next);
      onChangeEnd?.call(next);
    },
    child: SizedBox(
      width: double.infinity,
      child: Semantics(
        label: T(label),
        child: CupertinoSlider(
          value: value,
          max: max,
          divisions: divisions,
          activeColor: IosColors.blue,
          onChanged: onChanged,
          onChangeStart: onChangeStart,
          onChangeEnd: onChangeEnd,
        ),
      ),
    ),
  );
}

class IosSection extends StatelessWidget {
  const IosSection({
    super.key,
    this.title,
    this.header,
    this.footer,
    required this.children,
  });

  final String? title;
  final Widget? header;
  final String? footer;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 21, 16, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (header != null)
          header!
        else if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 0, 8),
            child: Text(
              T(title!).toUpperCase(),
              style: TextStyle(
                color: IosColors.secondary,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: ColoredBox(
            color: IosColors.surface,
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: EdgeInsets.only(left: 54),
                      child: Divider(
                        height: .5,
                        thickness: .5,
                        color: IosColors.separator,
                      ),
                    ),
                  children[i],
                ],
              ],
            ),
          ),
        ),
        if (footer != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
            child: Text(
              T(footer!),
              style: TextStyle(
                color: IosColors.secondary,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ),
      ],
    ),
  );
}

class IosRow extends StatelessWidget {
  const IosRow({
    super.key,
    required this.title,
    this.titleMaxLines = 1,
    this.subtitle,
    this.subtitleMaxLines = 1,
    this.leading,
    this.trailing,
    this.onTap,
    this.chevron = true,
  });

  final String title;
  final int titleMaxLines;
  final String? subtitle;
  final int subtitleMaxLines;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool chevron;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: onTap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 58),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            if (leading != null) ...[
              SizedBox(width: 30, height: 30, child: Center(child: leading)),
              const SizedBox(width: 11),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    T(title),
                    maxLines: titleMaxLines,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: IosColors.label, fontSize: 16),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      T(subtitle!),
                      maxLines: subtitleMaxLines,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: IosColors.secondary,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            ?trailing,
            if (chevron)
              Padding(
                padding: EdgeInsets.only(left: 8),
                child: Icon(
                  CupertinoIcons.chevron_right,
                  size: 15,
                  color: IosColors.secondary,
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

class IosPrimaryButton extends StatelessWidget {
  const IosPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    height: 50,
    child: CupertinoButton.filled(
      borderRadius: BorderRadius.circular(12),
      padding: EdgeInsets.zero,
      onPressed: onPressed,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 19, color: IosColors.onAccent),
            const SizedBox(width: 8),
          ],
          Text(
            T(label),
            style: TextStyle(
              color: IosColors.onAccent,
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    ),
  );
}
