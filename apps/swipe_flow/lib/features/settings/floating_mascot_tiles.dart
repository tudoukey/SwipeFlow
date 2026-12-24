import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/features/settings/settings_model.dart';
import 'package:swipe_flow/features/settings/settings_tiles.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/platform/floating_mascot.dart';
import 'package:swipe_flow/shared/permission_prompts.dart';

// "桌面动态挂件" (6.2.1+6037): the system-wide floating mascot on Android — its
// switch (asking for the overlay permission first when there is none, the
// system page then back to the app) and the style chips under it.

/// The switch of the floating mascot: on needs "显示在其他应用的上层"; the
/// system page opens with a short explanation and the mascot turns on when
/// the app comes back with the permission given.
class FloatingMascotTile extends ConsumerStatefulWidget {
  /// Creates the row.
  const new({required this.entry, super.key});

  /// The entry drawn.
  final SettingsEntry entry;

  @override
  ConsumerState<FloatingMascotTile> createState() => _FloatingMascotTileState();
}

class _FloatingMascotTileState extends ConsumerState<FloatingMascotTile> {
  bool _asking = false;
  bool _failed = false;

  Future<void> _change(bool on) async {
    final settings = ref.read(storeProvider).settings;
    if (!on) {
      setState(() {
        _asking = false;
        _failed = false;
      });
      writeSetting(ref, Settings.floatingMascotEnabled, false);
      unawaited(FloatingMascot.stop());
      return;
    }
    setState(() {
      _asking = true;
      _failed = false;
    });
    var allowed = await FloatingMascot.canDrawOverlays();
    if (!allowed && mounted) {
      final go = await showPermissionDialog(
        context,
        title: i18n('floating_mascot_permission_title'),
        message: i18n('floating_mascot_permission_message'),
        confirm: i18n('permission_go_enable'),
      );
      if (go) {
        await FloatingMascot.requestOverlayPermission();
        await nextResume();
        allowed = await FloatingMascot.canDrawOverlays();
      }
    }
    if (!mounted) return;
    if (!allowed) {
      setState(() => _asking = false);
      return;
    }
    // On before starting: the app's return to the front syncs the same setting.
    writeSetting(ref, Settings.floatingMascotEnabled, true);
    final started = await FloatingMascot.start(settings.get(Settings.floatingMascotStyle));
    if (!started) writeSetting(ref, Settings.floatingMascotEnabled, false);
    if (!mounted) return;
    setState(() {
      _asking = false;
      _failed = !started;
    });
  }

  @override
  Widget build(BuildContext context) {
    final on = watchSetting(ref, Settings.floatingMascotEnabled);
    return SettingsSwitchRow(
      key: widget.entry.rowKey,
      title: widget.entry.titleText,
      subtitle: _failed ? i18n('floating_mascot_start_failed') : widget.entry.descriptionText,
      subtitleColor: _failed ? Theme.of(context).colorScheme.error : null,
      icon: AppIcons.settingsOverlayPermission,
      value: on,
      busy: _asking,
      onChanged: _change,
    );
  }
}

/// The mascot style under the switch: the pink-haired girl, the glass cat or
/// both taking turns (capsule chips, greyed out while the switch is off).
class FloatingMascotStyleTile extends ConsumerWidget {
  /// Creates the row.
  const new({required this.entry, super.key});

  /// The entry drawn.
  final SettingsEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = watchSetting(ref, Settings.floatingMascotEnabled);
    final current = FloatingMascot.normalizeStyle(watchSetting(ref, Settings.floatingMascotStyle));
    final reason = i18n('settings_needs_on', args: {'name': i18n('floating_mascot')});
    return SettingsRow(
      key: entry.rowKey,
      icon: AppIcons.settingsAppearance,
      title: entry.titleText,
      subtitle: enabled ? entry.descriptionText : reason,
      enabled: enabled,
      below: Padding(
        padding: const EdgeInsets.only(top: 10, bottom: 2),
        child: SettingsChoiceChips<String>(
          options: [
            (
              value: FloatingMascot.stylePink,
              label: i18n('floating_mascot_style_pink'),
              key: const ValueKey('settings-floating-mascot-pink'),
            ),
            (
              value: FloatingMascot.styleCat,
              label: i18n('floating_mascot_style_cat'),
              key: const ValueKey('settings-floating-mascot-cat'),
            ),
            (
              value: FloatingMascot.styleCycle,
              label: i18n('floating_mascot_style_cycle'),
              key: const ValueKey('settings-floating-mascot-cycle'),
            ),
          ],
          selected: current,
          onSelected: enabled
              ? (value) {
                  writeSetting(ref, Settings.floatingMascotStyle, value);
                  unawaited(FloatingMascot.updateStyle(value));
                }
              : null,
        ),
      ),
    );
  }
}
