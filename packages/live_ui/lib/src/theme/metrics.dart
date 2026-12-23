import 'package:flutter/painting.dart';

// The corner radii and animation durations of docs/specs/UI.md §8.3 and
// §8.6, named once here (A01.2) instead of written at each use. The
// springs and fling thresholds of drags are `AppMotion` (motion.dart).

/// The corner radii (3.x `lib/common/style/theme.dart:113-184`, UI.md §8.3).
///
/// Room cards follow the "卡片设置" (`RoomCardAppearance.cornerRadius`,
/// default 20) and are not here; badges, swatches and other small marks keep
/// their own radius next to their size.
abstract final class AppRadii {
  /// Cards other than room cards, setting groups, framed blocks (20).
  static const double cardRadius = 20;
  static const BorderRadius card = BorderRadius.all(Radius.circular(cardRadius));

  /// Filled, outlined and elevated buttons, and other button-like blocks (20).
  static const BorderRadius button = BorderRadius.all(Radius.circular(20));

  /// Text buttons and small button-like targets (16).
  static const BorderRadius textButton = BorderRadius.all(Radius.circular(16));

  /// List and settings rows (12).
  static const BorderRadius listRow = BorderRadius.all(Radius.circular(12));

  /// Text fields (20: a soft capsule).
  static const double inputRadius = 20;
  static const BorderRadius input = BorderRadius.all(Radius.circular(inputRadius));

  /// Dialogs (28).
  static const double dialogRadius = 28;
  static const BorderRadius dialog = BorderRadius.all(Radius.circular(dialogRadius));

  /// Small menus beside their button and a tab's highlight (20).
  static const double menuRadius = 20;
  static const BorderRadius menu = BorderRadius.all(Radius.circular(menuRadius));

  /// Chips (18: a capsule at the 36-point chip height).
  static const double chipRadius = 18;
  static const BorderRadius chip = BorderRadius.all(Radius.circular(chipRadius));

  /// Toasts (24).
  static const double toastRadius = 24;
  static const BorderRadius toast = BorderRadius.all(Radius.circular(toastRadius));

  /// The top corners of a panel from the bottom (28).
  static const double panelTopRadius = 28;
  static const BorderRadius panelTop = BorderRadius.vertical(top: Radius.circular(panelTopRadius));

  /// The start corners of a panel from the side (24).
  static const double panelSideRadius = 24;
  static const BorderRadius panelSide = BorderRadius.horizontal(left: Radius.circular(panelSideRadius));
}

/// How long animations take (UI.md §8.6): instant feedback 100–150 ms, a
/// state change 150–250 ms, pages and panels 250–350 ms; leaving is faster
/// than entering. Pages follow the system's "remove animations" with
/// `MediaQuery.disableAnimations` themselves (a zero duration).
abstract final class AppDurations {
  /// The quickest feedback, and a small menu closing (100).
  static const Duration instant = Duration(milliseconds: 100);

  /// Feedback to a press or a hover, a small menu opening (150).
  static const Duration fast = Duration(milliseconds: 150);

  /// A state change: something fading or sliding in place (200).
  static const Duration normal = Duration(milliseconds: 200);

  /// A page part or panel coming in (300).
  static const Duration slow = Duration(milliseconds: 300);
}
