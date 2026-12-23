import 'package:material_ui/material_ui.dart';

/// The soft ambient canvas behind glass panes: a quiet cloud-white gradient
/// with an icy-blue glow at the top left and a mint/lavender bloom at the
/// bottom right in the light theme, and a deep slate-blue base with faint
/// cyan and indigo corner glows in the dark theme. The colour gives the
/// translucent panes something to refract, so they read as glass instead of
/// flat white.
///
/// The backdrop is a static, repaint-bounded layer: no blur, no animation
/// and no cost per frame. Wrap a transparent [Scaffold] with it. Pages that
/// sit below a floating glass bar use `extendBody: true` so the scrolling
/// content passes behind the bar and the backdrop shows through it too.
class GlassBackdrop extends StatelessWidget {
  /// Creates the backdrop; [child] is painted above it.
  const new({this.child, super.key});

  /// What floats over the backdrop (usually a transparent [Scaffold]).
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: ExcludeSemantics(
            child: RepaintBoundary(
              child: Stack(
                key: const ValueKey('glass-backdrop'),
                fit: StackFit.expand,
                children: dark ? _darkLayers : _lightLayers,
              ),
            ),
          ),
        ),
        if (child != null) child!,
      ],
    );
  }

  static const List<Widget> _lightLayers = [
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF9FBFF), Color(0xFFEDF3FC), Color(0xFFF3F6FF)],
          stops: [0, 0.52, 1],
        ),
      ),
      child: SizedBox.expand(),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(-0.95, -0.95),
          radius: 1.25,
          colors: [Color(0x99B9E1FF), Color(0x00B9E1FF)],
        ),
      ),
      child: SizedBox.expand(),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(0.95, -0.7),
          radius: 1.0,
          colors: [Color(0x5CDCD1FF), Color(0x00DCD1FF)],
        ),
      ),
      child: SizedBox.expand(),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(0.95, 0.95),
          radius: 1.25,
          colors: [Color(0x85C0F2E3), Color(0x00C0F2E3)],
        ),
      ),
      child: SizedBox.expand(),
    ),
  ];

  static const List<Widget> _darkLayers = [
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0B1220), Color(0xFF0E1726), Color(0xFF0A111F)],
          stops: [0, 0.52, 1],
        ),
      ),
      child: SizedBox.expand(),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(-0.95, -0.95),
          radius: 1.2,
          colors: [Color(0x6633B5D6), Color(0x0033B5D6)],
        ),
      ),
      child: SizedBox.expand(),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(0.95, 0.95),
          radius: 1.3,
          colors: [Color(0x663F4BD0), Color(0x003F4BD0)],
        ),
      ),
      child: SizedBox.expand(),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(-0.8, 0.9),
          radius: 1.0,
          colors: [Color(0x3D1D6E8C), Color(0x001D6E8C)],
        ),
      ),
      child: SizedBox.expand(),
    ),
  ];
}
