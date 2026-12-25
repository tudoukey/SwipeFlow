import 'dart:async';
import 'dart:developer';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/features/version/markdown_text.dart';
import 'package:swipe_flow/features/version/update_download.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/routes/app_navigator.dart';
import 'package:swipe_flow/routes/route_path.dart';
import 'package:swipe_flow/shared/app_prompts.dart';
import 'package:swipe_flow/shared/version/app_version.dart';
import 'package:swipe_flow/shared/version/update_feed.dart';

/// How long after home appears the start-up check runs (3.x
/// `HomePage.updateCheckDelay`).
const Duration startupUpdateCheckDelay = Duration(seconds: 2);

/// Returning to the foreground re-checks at most this often
/// ([Settings.lastAutoUpdateCheckAt]). Start-up always checks: a release
/// published minutes after the previous launch must still prompt, so the
/// budget only throttles foreground returns, never a fresh launch.
const Duration autoUpdateCheckInterval = Duration(minutes: 30);

/// Whether the automatic update check may run now: the switch is on and
/// either this is start-up ([startup], always due) or the last automatic
/// check is at least [autoUpdateCheckInterval] ago (never, or a clock
/// that moved backwards, counts as due).
bool autoUpdateCheckDue({
  required bool enabled,
  required int lastCheckAt,
  required DateTime now,
  bool startup = false,
}) {
  if (!enabled) return false;
  if (startup || lastCheckAt <= 0) return true;
  final elapsed = now.millisecondsSinceEpoch - lastCheckAt;
  return elapsed < 0 || elapsed >= autoUpdateCheckInterval.inMilliseconds;
}

/// How one automatic update check ended.
enum AutoUpdateCheckOutcome {
  /// The switch is off or the foreground budget has not elapsed.
  skipped,

  /// The feed could not be read fresh; the next foreground return (or
  /// the next launch) retries — failure never consumes the budget.
  failed,

  /// No installable update the user wants (none newer, or skipped).
  noUpdate,

  /// A newer version was offered in [NewVersionDialog]. Dismissing it
  /// without "不再提醒这个版本" prompts again on the next launch.
  updateShown,
}

bool _autoCheckRunning = false;

/// The automatic update check: [checkForUpdateOnStartup] behind the
/// switch and the foreground budget. Home calls it after start-up
/// ([startup] true, always due) and whenever the app returns to the
/// foreground; the manual check on the version page is not rate-limited.
/// The budget timestamp is recorded when the check finishes, whatever
/// the outcome, so a failed or empty check never locks out a launch.

Future<AutoUpdateCheckOutcome> checkForUpdateAutomatically(
  BuildContext context, {
  required SettingsStore settings,
  required UpdateFeed feed,
  AppPrompts? prompts,
  DateTime Function()? now,
  bool startup = false,
}) async {
  final clock = now ?? DateTime.now;
  // One automatic check at a time: a foreground return during the
  // start-up fetch must not queue a second dialog behind the first.
  if (_autoCheckRunning) return AutoUpdateCheckOutcome.skipped;
  if (!autoUpdateCheckDue(
    enabled: settings.get(Settings.enableAutoCheckUpdate),
    lastCheckAt: settings.get(Settings.lastAutoUpdateCheckAt),
    now: clock(),
    startup: startup,
  )) {
    return AutoUpdateCheckOutcome.skipped;
  }
  if (!context.mounted) return AutoUpdateCheckOutcome.failed;
  _autoCheckRunning = true;
  try {
    final outcome = await checkForUpdateOnStartup(context, settings: settings, feed: feed, prompts: prompts);
    // A failed fetch does not consume the foreground budget: the next
    // return to the foreground retries instead of staying silent for
    // half an hour (start-up always checks regardless).
    if (outcome != AutoUpdateCheckOutcome.failed) {
      await settings.set(Settings.lastAutoUpdateCheckAt, clock().millisecondsSinceEpoch);
    }
    return outcome;
  } finally {
    _autoCheckRunning = false;
  }
}

/// The start-up update check (3.x `HomePage._checkForStartupUpdate`): when
/// the setting `enableAutoCheckUpdate` is on and the repository has a newer
/// version the user did not skip ([Settings.skippedUpdateVersion]), shows
/// [NewVersionDialog] over [context]. Failures are quiet.
///
/// The dialog waits its turn among the app's prompts ([AppPrompts]: after a
/// share prompt) and then opens on the root navigator over whatever page
/// is current. It used to wait until home was on top again, which in
/// practice meant never: the fetch takes seconds, the user is already in
/// a feed or a room by then, and the prompt sat queued until the app was
/// killed — three releases in a row showed no dialog at all.
///
/// Home calls it once after its first frame (after
/// [startupUpdateCheckDelay]); 3.x fetched the files even with the setting
/// off, here nothing is fetched then.
Future<AutoUpdateCheckOutcome> checkForUpdateOnStartup(
  BuildContext context, {
  required SettingsStore settings,
  required UpdateFeed feed,
  AppPrompts? prompts,
}) async {
  if (!settings.get(Settings.enableAutoCheckUpdate)) return AutoUpdateCheckOutcome.skipped;
  try {
    final snapshot = await feed.check();
    if (snapshot == null || !context.mounted || !_sourceCurrent(settings, feed)) {
      return AutoUpdateCheckOutcome.failed;
    }
    final info = snapshot.info;
    // The about page shows "新版本 v…" from this (U.12b c3), also when the
    // version was skipped.
    noteCheckedUpdate(info);
    // The installed version is the latest: clean up stale SwipeFlow
    // installer APKs (a last-known snapshot is not a fresh confirmation).
    if (!info.isNewer && !snapshot.lastKnown) unawaited(cleanupUpdateApksAfterLatestCheck(context));
    // A last-known snapshot still prompts when it is newer: the feed
    // could not refresh this launch, but a known update must not be
    // swallowed (the user saw no dialog at all).
    if (!info.isInstallableUpdate || !_wanted(settings, info)) return AutoUpdateCheckOutcome.noUpdate;
    // Only this device's package (U.12b "本机") can be offered directly.
    // Missing native assets open the version page instead of another ABI.
    final packages = platformPackages(feed.platform, info, snapshot.files);
    final native = ProviderScope.containerOf(context, listen: false).read(nativePackageTitleProvider);
    // Missing this device's ABI is not permission to install another one.
    final package = packages.where((entry) => entry.$1 == native).firstOrNull?.$2;
    if (!context.mounted) return AutoUpdateCheckOutcome.failed;
    var shown = false;
    await (prompts ?? AppPrompts.instance).show<void>(
      AppPromptKind.update,
      () async {
        // The setting or the skip may have changed while it waited.
        if (!_sourceCurrent(settings, feed) || !info.isInstallableUpdate || !_wanted(settings, info)) {
          return;
        }
        final newer = foundUpdate.value;
        if (newer != null && newer.newerThan(info.version, info.buildNumber)) return;
        // Root navigator context: the dialog belongs to the app, not to
        // whichever page happened to start the check.
        final host = AppNavigator.navigatorContext ?? (context.mounted ? context : null);
        if (host == null || !host.mounted) return;
        shown = true;
        await showAppDialog<void>(
          context: host,
          builder: (_) => NewVersionDialog(
            info: info,
            package: package,
            settings: settings,
            sources: package == null
                ? const []
                : downloadSources(package.url, githubOrigin: settings.get(Settings.useGitHubOriginForUpdates)),
          ),
        );
      },
    );
    return shown ? AutoUpdateCheckOutcome.updateShown : AutoUpdateCheckOutcome.noUpdate;
  } on Object catch (error, stack) {
    log('Start-up update check skipped', name: 'Update', error: error, stackTrace: stack);
    return AutoUpdateCheckOutcome.failed;
  }
}

bool _sourceCurrent(SettingsStore settings, UpdateFeed feed) =>
    feed.isActive && feed.githubOrigin == settings.get(Settings.useGitHubOriginForUpdates);

bool _wanted(SettingsStore settings, UpdateInfo info) =>
    settings.get(Settings.enableAutoCheckUpdate) && !info.skippedAs(settings.get(Settings.skippedUpdateVersion));

/// From this width the "skip" box sits at the left of the button row (U.3d
/// c5), so a landscape phone shows the whole log.
const double newVersionWideFrom = 480;

/// "A new version is out" (3.x `NewVersionDialog`, docs/A-界面设计/A06-首页和全局/A06.3-全局弹窗):
/// "发现新版本 v…", the installed version and the project link (which keeps
/// the dialog open), the update notes under "更新内容" (scrolling on their
/// own when long), "不再提醒这个版本" when [settings] are given, and the
/// buttons "其他下载方式" (the version page), "取消" and "下载并安装" (the
/// in-app download of [package], [showUpdateDownload]). Without a package
/// the main button is "更新" and opens the version page.
///
/// Enter presses the main button, Esc and Back cancel.
class NewVersionDialog extends StatefulWidget {
  /// Shows [info]; [package] and its [sources] enable the in-app download.
  const new({required this.info, this.package, this.sources = const [], this.settings, super.key});

  /// The newer version.
  final UpdateInfo info;

  /// This platform's package, or null.
  final ReleaseFile? package;

  /// Its download mirrors ([downloadSources]).
  final List<String> sources;

  /// Where "不再提醒这个版本" is kept; without it the box is not shown.
  final SettingsStore? settings;

  @override
  State<NewVersionDialog> createState() => _NewVersionDialogState();
}

class _NewVersionDialogState extends State<NewVersionDialog> {
  final ScrollController _notesScroll = ScrollController();
  final FocusNode _notesFocus = FocusNode(debugLabel: 'update notes');
  bool _notesFocused = false;

  @override
  void dispose() {
    _notesScroll.dispose();
    _notesFocus.dispose();
    super.dispose();
  }

  KeyEventResult _onNotesKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final direction = switch (key) {
      LogicalKeyboardKey.arrowUp => -1,
      LogicalKeyboardKey.arrowDown => 1,
      _ => 0,
    };
    if (direction != 0 && _notesScroll.hasClients) {
      final position = _notesScroll.position;
      final next = (position.pixels + direction * position.viewportDimension * 0.8).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((next - position.pixels).abs() > 0.5) {
        _notesScroll.jumpTo(next);
        return KeyEventResult.handled;
      }
      // At either end the directional traversal reaches the project link
      // or footer. The notes must never hold the remote in an invisible node.
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  late bool _skip = widget.info.skippedAs(widget.settings?.get(Settings.skippedUpdateVersion) ?? '');

  bool get _inApp =>
      widget.info.isInstallableUpdate &&
      widget.package != null &&
      widget.package!.hasIntegrity &&
      fileMatchesUpdate(widget.info, widget.package!) &&
      widget.sources.isNotEmpty;

  // iOS installs the IPA with AltStore, SideStore or TrollStore, not from the
  // app: the main button opens the release page (A18.1 c13).
  Uri? get _releasePage => defaultTargetPlatform == TargetPlatform.iOS ? Uri.tryParse(widget.info.releaseUrl) : null;

  void _toggleSkip(bool? value) {
    final skip = value ?? false;
    setState(() => _skip = skip);
    unawaited(widget.settings?.set(Settings.skippedUpdateVersion, skip ? widget.info.skipToken : ''));
  }

  void _otherWays() {
    Navigator.pop(context);
    unawaited(AppNavigator.toNamed<void>(RoutePath.kVersionPage));
  }

  void _primary() {
    final navigator = Navigator.of(context);
    if (_releasePage case final page?) {
      navigator.pop();
      unawaited(AppNavigator.openExternal(page));
      return;
    }
    if (widget.package case final file? when _inApp) {
      final host = navigator.context;
      navigator.pop();
      unawaited(showUpdateDownload(host, file: file, sources: widget.sources, update: widget.info));
      return;
    }
    navigator.pop();
    unawaited(AppNavigator.toNamed<void>(RoutePath.kVersionPage));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final styles = context.textStyles;
    final body = styles.t14.copyWith(color: scheme.onSurface);
    final subtle = styles.t14.copyWith(color: scheme.onSurfaceVariant);
    final log = widget.info.log.trim();
    final skip = widget.settings == null
        ? null
        : InkWell(
            key: const ValueKey('new-version-skip'),
            onTap: () => _toggleSkip(!_skip),
            borderRadius: BorderRadius.circular(8),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(value: _skip, onChanged: _toggleSkip),
                  Text(i18n('update_skip_version'), style: body),
                  const SizedBox(width: 8),
                ],
              ),
            ),
          );
    final other = _inApp
        ? TextButton(
            key: const ValueKey('new-version-details'),
            onPressed: _otherWays,
            child: Text(i18n('update_other_ways')),
          )
        : null;
    final cancel = TextButton(
      key: const ValueKey('new-version-cancel'),
      onPressed: () => Navigator.pop(context),
      child: Text(i18n('cancel')),
    );
    final primary = FilledButton(
      key: const ValueKey('new-version-update'),
      onPressed: _primary,
      child: Text(
        i18n(_releasePage != null ? 'update_go_download_page' : (_inApp ? 'update_download_install' : 'update')),
      ),
    );
    final directional = MediaQuery.navigationModeOf(context) == NavigationMode.directional;
    Widget notes = SingleChildScrollView(
      key: const ValueKey('new-version-log'),
      controller: _notesScroll,
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            i18n('update_log_title'),
            style: styles.t13.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Theme(
            data: theme.copyWith(textTheme: theme.textTheme.copyWith(bodyMedium: body.copyWith(height: 1.5))),
            child: MarkdownText(log),
          ),
        ],
      ),
    );
    if (directional) {
      notes = Focus(
        focusNode: _notesFocus,
        onKeyEvent: _onNotesKey,
        onFocusChange: (focused) => setState(() => _notesFocused = focused),
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: AppRadii.listRow,
            border: _notesFocused ? Border.all(color: TvColors.focusRing, width: 3) : null,
          ),
          // SelectionArea consumes bare arrows for text selection. Keep
          // pointer selection, but give the remote a visible scroll target.
          child: ExcludeFocus(child: notes),
        ),
      );
    }
    return DialogButtonsTheme(
      child: DialogKeys(
        onEnter: _primary,
        child: Dialog(
          key: const ValueKey('new-version-dialog'),
          insetPadding: const EdgeInsets.all(appDialogMargin),
          clipBehavior: Clip.none,
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          shape: const RoundedRectangleBorder(borderRadius: AppRadii.dialog),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: appDialogWideMaxWidth),
            child: GlassSurface(
              radius: AppRadii.dialogRadius,
              tint: scheme.surfaceContainerHigh,
              opacity: theme.brightness == Brightness.dark ? 0.90 : 0.88,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= newVersionWideFrom;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            i18n('update_new_version_title', args: {'version': updateVersionLabel(widget.info)}),
                            style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 12,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(i18n('version_installed', args: {'version': appVersion}), style: subtle),
                              InkWell(
                                key: const ValueKey('new-version-open-project'),
                                borderRadius: BorderRadius.circular(4),
                                // The dialog stays (U.3d c2; 3.x closed it first).
                                onTap: () => unawaited(AppNavigator.openExternal(projectUrl)),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(i18n('open_source_free'), style: subtle.copyWith(color: scheme.primary)),
                                    const SizedBox(width: 2),
                                    Icon(AppIcons.openExternal, size: 16, color: scheme.primary),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (log.isNotEmpty) Flexible(child: notes),
                    if (skip != null && !wide)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 8, 24, 0),
                        child: Align(alignment: Alignment.centerLeft, child: skip),
                      ),
                    Padding(
                      padding: EdgeInsets.fromLTRB(wide && skip != null ? 14 : 24, 20, 24, 24),
                      // Left: the skip box (wide) or "其他下载方式"; the rest at
                      // the right, wrapping to a second line with a large font.
                      child: Row(
                        children: [
                          if (wide) ?skip else ?other,
                          Expanded(
                            child: Wrap(
                              alignment: WrapAlignment.end,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              runSpacing: 8,
                              children: [if (wide) ?other, cancel, primary],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
              ),
            ),
          ),
        ),
      ),
    );
  }
}
