import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/services.dart';

/// Whether the glass top bar is on: Android only (other platforms keep
/// their plain app bars), following `Settings.vodGlassTopBar`. The home
/// bottom bar's liquid glass (`Settings.liquidGlass`) is separate and
/// unchanged.
bool vodGlassTopBarEnabled(WidgetRef ref) =>
    defaultTargetPlatform == TargetPlatform.android && watchSetting(ref, Settings.vodGlassTopBar);

/// An app bar that can turn into frosted glass (stage 7): a translucent
/// tint over a [BackdropFilter] blur, so the page scrolls under it.
/// Use with `Scaffold(extendBodyBehindAppBar: glass)` and wrap the body
/// in [GlassAppBarInset] so content starts below the bar. With [glass]
/// off this is exactly a plain [AppBar].
///
/// The blur is deliberately modest (sigma 12, only this bar) to keep
/// the cost bounded on tablets scrolling grids underneath.
class GlassAppBar extends StatelessWidget implements PreferredSizeWidget {
  /// Creates the bar.
  const new({
    required this.glass,
    this.title,
    this.actions,
    this.leading,
    this.automaticallyImplyLeading = true,
    super.key,
  });

  /// Frosted glass instead of the plain bar.
  final bool glass;

  /// The title, as [AppBar.title].
  final Widget? title;

  /// The actions, as [AppBar.actions].
  final List<Widget>? actions;

  /// The leading widget, as [AppBar.leading].
  final Widget? leading;

  /// As [AppBar.automaticallyImplyLeading].
  final bool automaticallyImplyLeading;

  /// The blur behind the glass.
  static const double blurSigma = 20;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    if (!glass) {
      return AppBar(
        title: title,
        actions: actions,
        leading: leading,
        automaticallyImplyLeading: automaticallyImplyLeading,
      );
    }
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return AppBar(
      title: title,
      actions: actions,
      leading: leading,
      automaticallyImplyLeading: automaticallyImplyLeading,
      backgroundColor: scheme.surface.withValues(alpha: dark ? 0.34 : 0.38),
      elevation: 0,
      scrolledUnderElevation: 0,
      flexibleSpace: ClipRect(
        child: BackdropFilter(
          key: const ValueKey('glass-app-bar-blur'),
          filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

/// Insets a scaffold body below a glass [GlassAppBar] (the scaffold
/// must use `extendBodyBehindAppBar`); a pass-through when the bar is
/// plain, since the scaffold already places the body below it.
class GlassAppBarInset extends StatelessWidget {
  /// Creates the inset.
  const new({required this.glass, required this.child, super.key});

  /// Whether the bar above is glass.
  final bool glass;

  /// The body.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!glass) return child;
    final top = MediaQuery.paddingOf(context).top + kToolbarHeight;
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: child,
    );
  }
}
