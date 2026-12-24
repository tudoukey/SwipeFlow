import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/features/settings/settings_model.dart';
import 'package:swipe_flow/features/settings/settings_tiles.dart';
import 'package:swipe_flow/i18n/i18n.dart';

/// One cloud drive credential (6.2.1+6039): a masked row value, an input
/// dialog with an obscured field (`obscureText`), and a one-tap clear button
/// when a value is stored. An empty value keeps every request to that drive
/// switched off.
class PanCookieTile extends ConsumerWidget {
  /// Creates the row for [setting], reading its explanation from [helperKey].
  const new({required this.entry, required this.setting, required this.helperKey, super.key});

  /// The entry drawn.
  final SettingsEntry entry;

  /// The stored cookie (or 139 Authorization) setting.
  final StringSetting setting;

  /// The translation key of the input dialog's helper text.
  final String helperKey;

  String _masked(String value) {
    if (value.isEmpty) return i18n('pan_cookie_not_set');
    if (value.length <= 4) return '••••';
    return '••••••••${value.substring(value.length - 4)}';
  }

  Future<void> _edit(BuildContext context, WidgetRef ref) async {
    final current = ref.read(storeProvider).settings.get(setting);
    final value = await showAppInputDialog(
      context: context,
      title: entry.titleText,
      confirmLabel: i18n('save'),
      initial: current,
      label: entry.titleText,
      helper: i18n(helperKey),
      maxLength: 8192,
      obscure: true,
      allowEmpty: true,
      clearLabel: i18n('clear'),
      fieldKey: ValueKey('settings-pan-cookie-${setting.key}'),
      confirmKey: ValueKey('settings-pan-cookie-save-${setting.key}'),
    );
    if (value != null && context.mounted) writeSetting(ref, setting, value.trim());
  }

  Future<void> _clear(WidgetRef ref) => ref.read(storeProvider).settings.set(setting, '');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = watchSetting(ref, setting).trim();
    return SettingsLinkRow(
      key: entry.rowKey,
      icon: AppIcons.password,
      title: entry.titleText,
      subtitle: entry.descriptionText,
      chevron: false,
      valueWidget: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(_masked(value), maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          if (value.isNotEmpty)
            IconButton(
              icon: const Icon(AppIcons.delete, size: 20),
              tooltip: i18n('clear'),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              onPressed: () => unawaited(_clear(ref)),
            ),
        ],
      ),
      onTap: () => unawaited(_edit(context, ref)),
    );
  }
}
