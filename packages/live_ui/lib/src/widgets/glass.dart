import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:live_ui/src/theme/metrics.dart';
import 'package:material_ui/material_ui.dart';

/// Liquid glass (A01.5): a pane of frosted, tinted glass with a light rim,
/// for a bar that floats over scrolling content. Off by default
/// (`Settings.liquidGlass`); never over the video (UI.md §9.3).
///
/// Without [blur] (a phone with little memory, A01.5 c4) the pane is the
/// same tint, more opaque, and nothing behind it is blurred.
///
/// The look follows Pickle's liquid glass: a clear white-tinted top edge in
/// the light theme, a soft dark pane in the dark theme, a thin highlight
/// rim and two soft diffuse shadows. Use [GlassPane] instead on cards or
/// list rows where many panes share a screen: it paints the same material
/// without a live [BackdropFilter].
class GlassSurface extends StatelessWidget {
  /// Creates the pane.
  const new({
    required this.child,
    this.radius = GlassMetrics.barRadius,
    this.blur = true,
    this.tint,
    this.opacity,
    this.shadow = true,
    super.key,
  });

  /// What sits on the glass.
  final Widget child;

  /// The corners' radius.
  final double radius;

  /// Whether what is behind is blurred.
  final bool blur;

  /// The pane's colour; defaults to the scheme's `surfaceContainer`.
  final Color? tint;

  /// How opaque the tint is, 0 to 1 (top edge 0.05 lighter, bottom edge
  /// [opacity]); null keeps the theme's translucent glass.
  final double? opacity;

  /// Whether the pane casts its soft diffuse shadow.
  final bool shadow;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final shape = BorderRadius.circular(radius);
    final base = tint ?? scheme.surfaceContainer;
    final topAlpha = opacity != null
        ? math.max(0.0, math.min(1.0, opacity! - 0.05))
        : (dark ? 0.36 : 0.44);
    final bottomAlpha = opacity != null
        ? math.max(0.0, math.min(1.0, opacity!))
        : (dark ? 0.50 : 0.58);
    final topColor = blur
        ? (dark
              ? Color.alphaBlend(Colors.white.withValues(alpha: 0.10), base).withValues(alpha: topAlpha)
              : Color.alphaBlend(Colors.white.withValues(alpha: 0.55), base).withValues(alpha: topAlpha))
        : base.withValues(alpha: 0.92);
    final bottomColor = blur ? base.withValues(alpha: bottomAlpha) : base.withValues(alpha: 0.96);
    final pane = DecoratedBox(
      key: const ValueKey('glass-pane'),
      decoration: BoxDecoration(
        borderRadius: shape,
        // Lighter at the top, as light falls on curved glass.
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [topColor, bottomColor],
        ),
      ),
      child: CustomPaint(
        foregroundPainter: _GlassRimPainter(radius: radius, dark: dark),
        child: child,
      ),
    );
    return DecoratedBox(
      // The shadow only floating layers have (§9.3): soft, diffuse and
      // close, so the pane reads as lifted glass rather than a hard card.
      decoration: BoxDecoration(
        borderRadius: shape,
        boxShadow: shadow
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.30 : 0.10),
                  blurRadius: 28,
                  offset: const Offset(0, 10),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.16 : 0.05),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: ClipRRect(
        borderRadius: shape,
        child: blur
            ? BackdropFilter(
                key: const ValueKey('glass-blur'),
                filter: ImageFilter.blur(sigmaX: GlassMetrics.blurSigma, sigmaY: GlassMetrics.blurSigma),
                child: pane,
              )
            : pane,
      ),
    );
  }
}

/// A light-weight pane of liquid glass for cards, groups and list rows:
/// the same translucent gradient, thin highlight rim, soft shadow and
/// generous corners as [GlassSurface], without a [BackdropFilter]. Safe to
/// repeat across long scrolling lists, where a live blur per item would
/// drop frames.
class GlassPane extends StatelessWidget {
  /// Creates the pane.
  const new({
    required this.child,
    this.radius = AppRadii.cardRadius,
    this.padding,
    this.margin,
    this.tint,
    this.elevated = true,
    super.key,
  });

  /// What sits on the glass.
  final Widget child;

  /// The corners' radius.
  final double radius;

  /// Space between the pane's edge and [child].
  final EdgeInsetsGeometry? padding;

  /// Space around the pane.
  final EdgeInsetsGeometry? margin;

  /// The pane's colour; defaults to the scheme's `surfaceContainer`.
  final Color? tint;

  /// Whether the pane casts the soft diffuse shadow.
  final bool elevated;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final base = tint ?? scheme.surfaceContainer;
    final shape = BorderRadius.circular(radius);
    final top = dark
        ? Color.alphaBlend(Colors.white.withValues(alpha: 0.08), base).withValues(alpha: 0.46)
        : Color.alphaBlend(Colors.white.withValues(alpha: 0.55), base).withValues(alpha: 0.54);
    final bottom = dark ? base.withValues(alpha: 0.58) : base.withValues(alpha: 0.66);
    final content = padding == null ? child : Padding(padding: padding!, child: child);
    final pane = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: shape,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [top, bottom],
        ),
      ),
      child: CustomPaint(
        foregroundPainter: _GlassRimPainter(radius: radius, dark: dark),
        child: content,
      ),
    );
    final shadowed = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: shape,
        boxShadow: elevated
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.26 : 0.07),
                  blurRadius: 22,
                  offset: const Offset(0, 8),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.14 : 0.04),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: ClipRRect(borderRadius: shape, child: pane),
    );
    return margin == null ? shadowed : Padding(padding: margin!, child: shadowed);
  }
}

/// The sizes of liquid glass (A01.5).
abstract final class GlassMetrics {
  /// The blur behind the glass.
  static const double blurSigma = 28;

  /// What a bar on the glass paints behind itself: nothing, the glass
  /// shows through.
  static const Color clear = Color(0x00000000);

  /// A floating bar's corners: a capsule at [barHeight].
  static const double barRadius = 34;

  /// The floating bottom bar's height.
  static const double barHeight = 68;

  /// The floating bar's height when the bottom bar is compact (V02.11,
  /// issue #9: "底栏高度太高").
  static const double barHeightCompact = 56;

  /// The plain bar's height when the bottom bar is compact; Material's
  /// own is 80.
  static const double plainBarHeightCompact = 64;

  /// The gap at the floating bar's sides, and under it where the system
  /// leaves no room at the bottom.
  static const double barMargin = 12;

  /// The floating bar's widest: on a tablet (V02.6) the capsule stays this
  /// wide in the middle instead of spreading its few items across the
  /// screen; a phone is narrower anyway.
  static const double barMaxWidth = 560;

  /// The room under the floating bar, from the screen's bottom edge
  /// (V02.11, issue #9: "玻璃底栏下面空了好多"). Over a home indicator or a
  /// gesture handle the capsule sits just clear of it, as iOS 26's own bar
  /// does, rather than [barMargin] above the whole of [safeBottom]: iOS
  /// draws its indicator at the bottom of the 34 (the capsule 20 up),
  /// Android its handle in the middle of the inset (the capsule 6 above
  /// it). Android's buttons, a taller inset, keep [barMargin] above them.
  static double barGap({required double safeBottom, required bool ios}) {
    if (safeBottom <= 0) return barMargin;
    if (ios) return math.max(barMargin, safeBottom - 14);
    if (safeBottom > 40) return safeBottom + barMargin;
    return math.max(barMargin, safeBottom / 2 + 8);
  }
}

/// The light rim of [GlassSurface]: brighter along the top-left edge,
/// fading out, and a faint return along the bottom-right, the highlight a
/// curved edge catches. A hairline dark/light ring underneath defines the
/// pane on light or dark pages.
class _GlassRimPainter extends CustomPainter {
  new({required this.radius, required this.dark});

  final double radius;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rim = RRect.fromRectAndRadius(rect.deflate(0.5), Radius.circular(radius));
    // A faint defined edge, so clear glass still reads on a white page.
    canvas.drawRRect(
      rim,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = (dark ? Colors.white : Colors.black).withValues(alpha: dark ? 0.16 : 0.05),
    );
    const light = Colors.white;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = dark ? 1.0 : 1.1
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          light.withValues(alpha: dark ? 0.26 : 0.95),
          light.withValues(alpha: dark ? 0.06 : 0.22),
          light.withValues(alpha: 0),
          light.withValues(alpha: dark ? 0.16 : 0.52),
        ],
        stops: const [0, 0.40, 0.62, 1],
      ).createShader(rect);
    canvas.drawRRect(rim, paint);
    // A soft sheen inside the top edge.
    final sheen = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.center,
        colors: [
          light.withValues(alpha: dark ? 0.10 : 0.28),
          light.withValues(alpha: 0),
        ],
      ).createShader(rect);
    canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)), sheen);
  }

  @override
  bool shouldRepaint(_GlassRimPainter oldDelegate) => oldDelegate.radius != radius || oldDelegate.dark != dark;
}

/// How far a floating glass bar covers the bottom of the page under it
/// (A01.5): scrolling content adds it below its last item, so the end can
/// be scrolled clear of the bar. Zero without a floating bar.
class GlassBarInset extends InheritedWidget {
  /// Provides [inset] below.
  const new({required this.inset, required super.child, super.key});

  /// The height covered.
  final double inset;

  /// The height covered where [context] is: zero outside a floating bar.
  static double of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<GlassBarInset>()?.inset ?? 0;

  @override
  bool updateShouldNotify(GlassBarInset oldWidget) => oldWidget.inset != inset;
}

/// Room for a floating glass bar (A01.5).
extension GlassBarPadding on EdgeInsets {
  /// These insets with [GlassBarInset.of] added at the bottom.
  EdgeInsets withGlassBar(BuildContext context) => copyWith(bottom: bottom + GlassBarInset.of(context));
}
