import 'dart:async';
import 'dart:developer' show log;
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_net/live_net.dart';
import 'package:live_store/live_store.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:swipe_flow/app/downloads.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/features/version/download_directory_dialog.dart';
import 'package:swipe_flow/features/version/update_cleanup.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/platform/plugins.dart' show pickDownloadDirectory;
import 'package:swipe_flow/platform/system_access.dart';
import 'package:swipe_flow/platform/system_permissions.dart';
import 'package:swipe_flow/routes/app_navigator.dart';
import 'package:swipe_flow/routes/route_path.dart';
import 'package:swipe_flow/shared/permission_prompts.dart';
import 'package:swipe_flow/shared/version/app_version.dart';
import 'package:swipe_flow/shared/version/update_feed.dart';

/// What the update download uses (replaced in tests): the downloader over
/// the app's HTTP client, the folder, and how a finished file is opened.
final class UpdateDownloadTools {
  /// Creates the tools; without [settings] the download folder is not asked
  /// for.
  const new({
    required this.downloader,
    required this.folder,
    this.pickFastest = true,
    this.settings,
    this.defaultFolder,
    this.pickFolder,
    this.legacyFolders,
  });

  /// Downloads through the app's HTTP client (app proxy, logging).
  final FileDownloader downloader;

  /// Where update packages are saved: the dedicated update folder
  /// ([defaultUpdateApkDirectory]), created automatically on download.
  final Future<Directory> Function() folder;

  /// Whether the fastest mirror is raced for first (off in tests).
  final bool pickFastest;

  /// Where the folder choice is kept ([Settings.downloadDirectoryPath],
  /// [Settings.downloadDirectoryDecisionMade]).
  final SettingsStore? settings;

  /// The platform's default folder.
  final Future<Directory> Function()? defaultFolder;

  /// The system folder picker; null where there is none.
  final Future<String?> Function()? pickFolder;

  /// Older folders where update APKs may already exist (public
  /// `Download/SwipeFlow`, a custom folder): checked only to reuse a verified
  /// package and to clean up SwipeFlow installer APKs.
  final Future<List<Directory>> Function()? legacyFolders;
}

/// The update download's tools.
final Provider<UpdateDownloadTools> updateDownloadToolsProvider = Provider((ref) {
  final services = ref.watch(appServicesProvider);
  return UpdateDownloadTools(
    downloader: FileDownloader(services.http, site: 'update'),
    folder: () => defaultUpdateApkDirectory(dataRoot: services.dataRoot),
    settings: services.store.settings,
    defaultFolder: () => defaultDownloadDirectory(dataRoot: services.dataRoot),
    pickFolder: pickDownloadDirectory,
    legacyFolders: () => legacyUpdateApkDirectories(
      dataRoot: services.dataRoot,
      customPath: services.store.settings.get(Settings.downloadDirectoryPath),
    ),
  );
});

/// Downloads [file] in the app (3.x `downloadAndInstallApk`): on Android an
/// APK needs "install unknown apps" first (3.x asked before downloading);
/// the dedicated update folder is created automatically (no folder dialog);
/// then the download dialog: progress,
/// cancel, resume, then install (Android hands the APK to the system
/// installer, Windows runs the installer) or open its folder. [sources]
/// are the mirrors in order ([downloadSources]); the fastest is tried
/// first. [version] names the download in the dialog. Only one dialog is active
/// at a time; closing it does not mean cancelled file I/O has settled. Within
/// one Dart isolate, the downloader serializes each normalized absolute target
/// through cleanup before reuse; different targets may proceed independently.
/// [update] must identify a strictly newer, matching package.
/// Only explicit, confirmed release-history downloads set [historical], with
/// [historicalRelease] retaining any release-level build constraints.
///
/// The download itself lives in a single process-wide [UpdateDownloadTask]
/// ([_task]): closing the dialog with "后台下载" or opening it again for the
/// same package reattaches to the running download (live progress) or to the
/// finished file ("立即安装") instead of downloading it a second time. A file
/// already present in the target folder that matches the release's exact
/// size and SHA-256 is reused as complete as well.
Future<void> showUpdateDownload(
  BuildContext context, {
  required ReleaseFile file,
  required List<String> sources,
  String? version,
  UpdateInfo? update,
  bool historical = false,
  ReleaseInfo? historicalRelease,
}) {
  if (!historical &&
      (update == null ||
          !update.isInstallableUpdate ||
          !fileMatchesUpdate(update, file) ||
          sources.any((source) => !downloadSources(file.url, githubOrigin: false).contains(source)))) {
    AppNavigator.toast(i18n('version_download_not_update'));
    return Future.value();
  }
  final active = _dialogFuture;
  if (active != null) return active;
  final uris = [for (final source in sources) ?updateDownloadUri(source)];
  if (uris.isEmpty) {
    AppNavigator.toast(i18n('download_failed'));
    return Future.value();
  }
  late final Future<void> future;
  future = _download(
    context,
    file: file,
    sources: uris,
    version: update?.version ?? historicalRelease?.version ?? version,
    buildNumber: update?.buildNumber ?? historicalRelease?.buildNumber,
    releaseIdentityValid: historicalRelease?.matchesFileBuild(file) ?? true,
  ).whenComplete(() {
    if (identical(_dialogFuture, future)) _dialogFuture = null;
  });
  _dialogFuture = future;
  return future;
}

/// The dialog showing right now (closed does not stop the download).
Future<void>? _dialogFuture;

/// The current update download session, kept across dialog closes so the
/// progress, the finished file and the install action survive "后台下载".
UpdateDownloadTask? _task;

/// The task whose dialog is on screen.
UpdateDownloadTask? _dialogTask;

Future<void> _download(
  BuildContext context, {
  required ReleaseFile file,
  required List<Uri> sources,
  String? version,
  int? buildNumber,
  bool releaseIdentityValid = true,
}) async {
  final tools = ProviderScope.containerOf(context, listen: false).read(updateDownloadToolsProvider);
  final name = safeDownloadFileName(file.url, suggested: file.name);
  // Browser fallback is explicit and requires neither install permission nor a folder.
  if (!file.hasIntegrity || !releaseIdentityValid || updateDownloadUri(file.url)?.scheme != 'https') {
    if (!context.mounted) return;
    final message = i18n(
      file.hasInvalidIntegrity || !releaseIdentityValid || updateDownloadUri(file.url)?.scheme != 'https'
          ? 'update_download_metadata_invalid'
          : 'update_download_metadata_missing',
    );
    final errorTask = UpdateDownloadTask(
      tools: tools,
      file: file,
      sources: const [],
      name: name,
      target: File(name),
      version: version,
      buildNumber: buildNumber,
      releaseIdentityValid: releaseIdentityValid,
      initialError: message,
    );
    await _openTaskDialog(context, errorTask);
    return;
  }

  // 1. The same package is already downloading or finished in this process:
  // reattach instead of starting a second download over the same .part file.
  var session = _task;
  if (session != null && session.matches(file)) {
    final sameFolder = await _sameFolder(tools, session);
    if (session.phase == UpdateDownloadPhase.done) {
      if (!sameFolder || !await session.downloadedFileExists()) session = null;
    }
    if (session != null) {
      if (!context.mounted) return;
      await _openTaskDialog(context, session);
      return;
    }
  }

  if (Platform.isAndroid && name.toLowerCase().endsWith('.apk')) {
    try {
      if (!await SystemAccess.canInstallPackages()) {
        AppNavigator.toast(i18n('grant_install_permission'));
        await SystemAccess.openInstallSettings();
        return;
      }
    } on Object catch (error) {
      AppNavigator.toast('${i18n('request_install_permission_failed')}$error');
      return;
    }
  }
  if (!context.mounted) return;
  final Directory folder;
  try {
    folder = await tools.folder();
    // The dedicated update folder is created on first use: no folder dialog.
    await folder.create(recursive: true);
  } on Object {
    AppNavigator.toast(i18n('download_directory_permission_hint'));
    return;
  }
  final target = File(p.join(folder.path, name));
  // 2. A finished file from an earlier run (app restarted): reuse it only
  // when its exact size and SHA-256 match the release. An older version's
  // copy in a legacy folder (public Download/SwipeFlow, custom folder) is
  // reused too; new downloads always go to the dedicated update folder.
  final verified = (await _verifiedExistingFile(target, file)) ? target : await _verifiedLegacyFile(tools, name, file);
  if (verified != null) {
    final reused = UpdateDownloadTask(
      tools: tools,
      file: file,
      sources: sources,
      name: name,
      target: verified,
      version: version,
      buildNumber: buildNumber,
      releaseIdentityValid: releaseIdentityValid,
      alreadyDownloaded: true,
    );
    _replaceTask(reused);
    if (!context.mounted) return;
    await _openTaskDialog(context, reused);
    return;
  }

  final task = UpdateDownloadTask(
    tools: tools,
    file: file,
    sources: sources,
    name: name,
    target: target,
    version: version,
    buildNumber: buildNumber,
    releaseIdentityValid: releaseIdentityValid,
  );
  _replaceTask(task);
  if (!context.mounted) return;
  await _openTaskDialog(context, task);
}

/// Whether [tools]'s current folder is the one [task] writes to.
Future<bool> _sameFolder(UpdateDownloadTools tools, UpdateDownloadTask task) async {
  try {
    final folder = await tools.folder();
    return p.equals(p.normalize(folder.absolute.path), p.normalize(task.target.parent.absolute.path));
  } on Object {
    return false;
  }
}

/// Whether [target] already holds exactly [file]'s bytes (size + SHA-256).
Future<bool> _verifiedExistingFile(File target, ReleaseFile file) async {
  final size = file.sizeBytes;
  final sha = file.sha256?.toLowerCase();
  if (size == null || sha == null) return false;
  try {
    if (!await target.exists()) return false;
    if (await target.length() != size) return false;
    final digest = await crypto.sha256.bind(target.openRead()).first;
    return digest.toString() == sha;
  } on Object {
    return false;
  }
}

/// An already verified copy of [name] in one of the legacy update folders.
Future<File?> _verifiedLegacyFile(UpdateDownloadTools tools, String name, ReleaseFile file) async {
  final legacy = tools.legacyFolders;
  if (legacy == null) return null;
  List<Directory> directories;
  try {
    directories = await legacy();
  } on Object {
    return null;
  }
  for (final directory in directories) {
    final candidate = File(p.join(directory.path, name));
    if (await _verifiedExistingFile(candidate, file)) return candidate;
  }
  return null;
}

/// Deletes stale SwipeFlow installer APKs (at or older than the running
/// version) from the dedicated update folder and the legacy folders; the
/// package currently downloading and `.part` files are kept. Failures only
/// go to the log.
Future<int> cleanupUpdateApks(UpdateDownloadTools tools) async {
  final directories = <Directory>[];
  try {
    directories.add(await tools.folder());
  } on Object catch (error, stack) {
    log('Could not resolve update folder for cleanup', name: 'Update', error: error, stackTrace: stack);
  }
  final legacy = tools.legacyFolders;
  if (legacy != null) {
    try {
      directories.addAll(await legacy());
    } on Object catch (error, stack) {
      log('Could not resolve legacy update folders for cleanup', name: 'Update', error: error, stackTrace: stack);
    }
  }
  final active = _task;
  final keep = <String>{};
  if (active != null && active.phase == UpdateDownloadPhase.downloading) keep.add(active.target.path);
  return cleanupStaleUpdateApks(
    directories: directories,
    installedVersion: appVersion,
    installedBuild: appBuild,
    keepPaths: keep,
    onLog: (message, [error]) => log(message, name: 'Update', error: error),
  );
}

/// Runs [cleanupUpdateApks] for [context] after a check confirmed the
/// installed version is the latest. Quiet: never interrupts the user.
Future<void> cleanupUpdateApksAfterLatestCheck(BuildContext context) async {
  try {
    if (!context.mounted) return;
    final tools = ProviderScope.containerOf(context, listen: false).read(updateDownloadToolsProvider);
    await cleanupUpdateApks(tools);
  } on Object catch (error, stack) {
    log('Update package cleanup failed', name: 'Update', error: error, stackTrace: stack);
  }
}

void _replaceTask(UpdateDownloadTask task) {
  final old = _task;
  if (old != null && !identical(old, task)) old.retire();
  _task = task;
}

Future<void> _openTaskDialog(BuildContext context, UpdateDownloadTask task) async {
  if (!context.mounted) return;
  if (_dialogTask != null) return;
  _dialogTask = task;
  try {
    await showAppDialog<void>(
      context: context,
      dismissible: false,
      builder: (_) => UpdateDownloadDialog(task: task),
    );
  } finally {
    if (identical(_dialogTask, task)) _dialogTask = null;
  }
}

/// Makes sure the download has a folder (3.x `_ensureDownloadDirectorySelected`):
/// asks when the chosen folder is gone or not writable, or when the user
/// never answered and the default folder does not exist yet. "使用默认目录"
/// remembers the default; "选择目录" opens the system picker; cancelling
/// either cancels the download with "未选择下载目录，已取消下载". Whether to go on.
Future<bool> ensureDownloadDirectory(BuildContext context, UpdateDownloadTools tools) async {
  final settings = tools.settings;
  final defaultFolder = tools.defaultFolder;
  if (settings == null || defaultFolder == null) return true;
  final custom = settings.get(Settings.downloadDirectoryPath).trim();
  final bool ask;
  if (custom.isNotEmpty) {
    ask = !Directory(custom).existsSync() || !await canWriteDirectory(Directory(custom));
  } else {
    ask = !settings.get(Settings.downloadDirectoryDecisionMade) && !(await defaultFolder()).existsSync();
  }
  if (!ask) return true;
  final defaultPath = (await defaultFolder()).path;
  if (!context.mounted) return false;
  final pick = tools.pickFolder;
  final choice = await showDownloadDirectoryDialog(context, defaultPath: defaultPath, canPick: pick != null);
  switch (choice) {
    case null:
      AppNavigator.toast(i18n('download_directory_not_selected'));
      return false;
    case DownloadDirectoryChoice.useDefault:
      await settings.setAll({Settings.downloadDirectoryPath: '', Settings.downloadDirectoryDecisionMade: true});
      return true;
    case DownloadDirectoryChoice.pick:
      String? picked;
      try {
        picked = await pick?.call();
      } on Object {
        picked = null;
      }
      if (picked == null || picked.trim().isEmpty) {
        AppNavigator.toast(i18n('download_directory_not_selected'));
        return false;
      }
      await settings.setAll({
        Settings.downloadDirectoryPath: picked.trim(),
        Settings.downloadDirectoryDecisionMade: true,
      });
      if (await canWriteDirectory(Directory(picked.trim()))) return true;
      AppNavigator.toast(i18n('download_directory_permission_hint'));
      return false;
  }
}

/// Where the download dialog is.
enum UpdateDownloadPhase {
  /// Downloading (or preparing).
  downloading,

  /// Stopped by an error; what arrived is kept.
  failed,

  /// The file is complete.
  done,
}

/// From this text scale the dialog stacks its icon over the title and its
/// buttons in a column (3.x did that below 420 wide too, U.3d c10).
const double updateDownloadStackedScale = 1.5;

const MethodChannel _downloadChannel = MethodChannel('swipe_flow/update_download');

/// Android's update notifications and foreground service: progress with
/// percentage and transferred size, completion, stop, clear. Best effort:
/// failures never break the download, which stays resumable either way.
Future<void> _notifyDownload(
  String method, {
  String? title,
  int? percent,
  String? detail,
  String? path,
  String? version,
}) async {
  if (kIsWeb || !Platform.isAndroid) return;
  try {
    await _downloadChannel.invokeMethod<void>(method, {
      'title': ?title,
      'percent': ?percent,
      'detail': ?detail,
      'path': ?path,
      'version': ?version,
    });
  } on Object {
    // No service (tests, restrictions): the download itself continues.
  }
}

/// Listens for taps on the update notifications (`tapped` from
/// `UpdateDownloadPlugin`) and opens what they point at: the live dialog for
/// a progress notification, the finished dialog/installer for a completion.
Future<void> startUpdateDownloadTapListener() async {
  if (kIsWeb || !Platform.isAndroid || _tapsListening) return;
  _tapsListening = true;
  _downloadChannel.setMethodCallHandler((call) async {
    if (call.method == 'tapped') {
      final raw = call.arguments;
      final args = <String, Object?>{
        if (raw is Map)
          for (final entry in raw.entries)
            if (entry.key is String) '${entry.key}': entry.value,
      };
      unawaited(_handleUpdateDownloadTap(args));
    }
    return null;
  });
  try {
    final pending = await _downloadChannel.invokeListMethod<Object?>('listenTaps') ?? const [];
    for (final raw in pending) {
      if (raw is Map) {
        final args = <String, Object?>{
          for (final entry in raw.entries)
            if (entry.key is String) '${entry.key}': entry.value,
        };
        unawaited(_handleUpdateDownloadTap(args));
      }
    }
  } on PlatformException {
    // An older native side without tap forwarding.
  } on MissingPluginException {
    // A build without the native side.
  }
}

bool _tapsListening = false;

Future<void> _handleUpdateDownloadTap(Map<String, Object?> args) async {
  final kind = args['kind'] as String?;
  final path = args['path'] as String?;
  final context = await _navigatorReady();
  if (context == null || !context.mounted) return;
  final task = _task;
  if (task != null) {
    if (task.phase == UpdateDownloadPhase.done || kind != 'complete') {
      await _openTaskDialog(context, task);
      return;
    }
  }
  // No session (the process was restarted after the download finished):
  // the completion notification carries the file, so open its installer.
  if (kind == 'complete' && path != null && path.isNotEmpty) {
    final file = File(path);
    var exists = false;
    try {
      exists = await file.exists();
    } on Object {
      exists = false;
    }
    if (exists) {
      if (Platform.isAndroid && path.toLowerCase().endsWith('.apk')) {
        var allowed = false;
        try {
          allowed = await SystemAccess.canInstallPackages();
        } on Object {
          allowed = false;
        }
        if (!allowed) {
          AppNavigator.toast(i18n('grant_install_permission'));
          await SystemAccess.openInstallSettings();
          return;
        }
      }
      var opened = false;
      try {
        opened = await AppNavigator.openFile(path);
      } on Object {
        opened = false;
      }
      if (!opened) AppNavigator.toast(i18n('download_open_failed'));
      return;
    }
  }
  // Nothing to reopen: go to the update page.
  try {
    unawaited(AppNavigator.toNamed<void>(RoutePath.kVersionPage));
  } on Object {
    // No router yet (unlikely after _navigatorReady).
  }
}

Future<BuildContext?> _navigatorReady({Duration timeout = const Duration(seconds: 10)}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final context = AppNavigator.navigatorContext;
    if (context != null && context.mounted) return context;
    if (DateTime.now().isAfter(deadline)) return null;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// One update download, shared by the dialog, the notification tap and
/// re-entry: progress, finished file, failures and retries live here rather
/// than in a dialog that may be closed for "后台下载".
final class UpdateDownloadTask extends ChangeNotifier {
  /// Creates the task; [alreadyDownloaded] starts directly in the done state
  /// (a verified file on disk), [initialError] in the failed state with no
  /// transfer (invalid release metadata).
  UpdateDownloadTask({
    required this.tools,
    required this.file,
    required this.sources,
    required this.name,
    required this.target,
    this.version,
    this.buildNumber,
    this.releaseIdentityValid = true,
    bool alreadyDownloaded = false,
    String? initialError,
  }) {
    if (alreadyDownloaded) {
      phase = UpdateDownloadPhase.done;
      downloaded = target;
      received = file.sizeBytes ?? 0;
      total = file.sizeBytes;
      _started = true;
    } else if (initialError != null) {
      phase = UpdateDownloadPhase.failed;
      message = initialError;
      messageIsError = true;
      _started = true;
    }
  }

  /// The tools (downloader, folder, settings).
  final UpdateDownloadTools tools;

  /// The package.
  final ReleaseFile file;

  /// Where it can be downloaded, in order.
  final List<Uri> sources;

  /// The safe file name.
  final String name;

  /// The destination file.
  final File target;

  /// The version, for the title.
  final String? version;

  /// The coherent update or release build, when provided.
  final int? buildNumber;

  /// Explicit malformed or conflicting release metadata blocks in-app transfer.
  final bool releaseIdentityValid;

  /// Where the task is.
  UpdateDownloadPhase phase = UpdateDownloadPhase.downloading;

  CancelToken _cancel = CancelToken();

  /// Bytes received so far and the whole size when known.
  int received = 0;
  int? total;

  /// The finished, verified file.
  File? downloaded;

  /// The status line's message (preparing / retry / error).
  String? message;

  /// Whether [message] is an error (red).
  bool messageIsError = false;

  /// Whether the installer is being opened.
  bool opening = false;

  /// Whether opening the finished file failed.
  bool openFailed = false;

  int _autoRetries = 0;
  int _notifiedPercent = -1;
  int _notifiedBytes = 0;
  Timer? _retryTimer;
  bool _started = false;
  bool _attached = false;

  /// Automatic retries after a network failure (the .part file resumes, so a
  /// retry never restarts from zero).
  static const int _maxAutoRetries = 5;

  /// Whether the same release file (identity) is being handled.
  bool matches(ReleaseFile other) =>
      file.url == other.url &&
      file.sha256 == other.sha256 &&
      file.sizeBytes == other.sizeBytes &&
      name == safeDownloadFileName(other.url, suggested: other.name);

  /// Whether the package can be verified and installed in the app.
  bool get canVerify =>
      file.hasIntegrity && releaseIdentityValid && updateDownloadUri(file.url)?.scheme == 'https';

  /// Whether background download notifications are wanted.
  bool get notificationsOn => tools.settings?.get(Settings.updateDownloadNotification) ?? true;

  int? get _buildNumber {
    if (buildNumber case final build?) return build;
    final version = this.version?.trim().replaceFirst(RegExp('^[vV]'), '');
    if (version == null) return null;
    final match = RegExp('^SwipeFlow-${RegExp.escape(version)}-(\\d+)-').firstMatch(file.name);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  /// Whether the finished file still exists (for reusing a done session).
  Future<bool> downloadedFileExists() async {
    final file = downloaded;
    if (file == null) return false;
    try {
      return await file.exists();
    } on Object {
      return false;
    }
  }

  /// A dialog starts showing this task.
  void attach() {
    _attached = true;
    if (notificationsOn && phase != UpdateDownloadPhase.downloading) unawaited(_notify('clear'));
  }

  /// The dialog closed (downloaded to the background or closed).
  void detach() {
    _attached = false;
  }

  /// Starts the transfer once; a done/error task is not started.
  void start() {
    if (_started) return;
    _started = true;
    unawaited(_run());
  }

  /// Retries a failed transfer (manual "重试" or automatic foreground resume).
  Future<void> retry() async {
    if (phase == UpdateDownloadPhase.downloading && !_cancel.isCancelled) return;
    _autoRetries = 0;
    await _run();
  }

  /// Back in the foreground after a failure: resume automatically.
  void autoResumeOnForeground() {
    if (phase != UpdateDownloadPhase.failed || !canVerify) return;
    _autoRetries = 0;
    unawaited(_run());
  }

  /// Stops this task because a different package replaced it.
  void retire() {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!_cancel.isCancelled) _cancel.cancel();
    if (notificationsOn) {
      unawaited(_notify('stop'));
      unawaited(_notify('clear'));
    }
  }

  Future<void> _run() async {
    if (!canVerify) {
      _fail(
        i18n(
          file.hasInvalidIntegrity ||
                  !releaseIdentityValid ||
                  updateDownloadUri(file.url)?.scheme != 'https'
              ? 'update_download_metadata_invalid'
              : 'update_download_metadata_missing',
        ),
      );
      return;
    }
    phase = UpdateDownloadPhase.downloading;
    _cancel = CancelToken();
    message = null;
    messageIsError = false;
    downloaded = null;
    opening = false;
    openFailed = false;
    received = 0;
    total = null;
    notifyListeners();
    final cancel = _cancel;
    _notifiedPercent = -1;
    _notifiedBytes = 0;
    if (notificationsOn) unawaited(_notify('start', title: _downloadingTitle, percent: -1));
    try {
      if (!await canWriteDirectory(target.parent)) {
        _fail(i18n('download_directory_permission_hint'));
        return;
      }
      final canonical = updateDownloadUri(file.url);
      if (canonical == null || canonical.scheme != 'https') {
        _fail(i18n('update_download_metadata_invalid'));
        return;
      }
      final sources = this.sources;
      Uri? fastest;
      if (tools.pickFastest && sources.length > 1) {
        final http = tools.downloader.http;
        fastest = await fastestUrl(http, 'update', sources, timeout: const Duration(seconds: 10));
      }
      if (cancel.isCancelled) return;
      final done = await tools.downloader.download(
        boundedDownloadSources(sources, canonical: canonical, fastest: fastest),
        target,
        integrity: DownloadIntegrity(
          canonicalUrl: canonical,
          sizeBytes: file.sizeBytes!,
          sha256: file.sha256!,
          version: version?.trim().replaceFirst(RegExp('^[vV]'), ''),
          buildNumber: _buildNumber,
        ),
        cancel: cancel,
        onProgress: _onProgress,
      );
      if (cancel.isCancelled) return;
      phase = UpdateDownloadPhase.done;
      downloaded = done;
      received = file.sizeBytes ?? received;
      total = file.sizeBytes ?? total;
      message = null;
      openFailed = false;
      notifyListeners();
      if (notificationsOn) {
        if (_attached) {
          await _notify('stop');
        } else {
          await _notify(
            'complete',
            title: i18n('update_download_notify_complete_title'),
            detail: completeDetail,
            path: done.path,
            version: version,
          );
          AppNavigator.toast(i18n('download_complete'));
        }
      } else if (!_attached) {
        AppNavigator.toast(i18n('download_complete'));
      }
    } on DownloadException catch (error) {
      if (error.reason == DownloadFailure.cancelled) return;
      if (error.reason == DownloadFailure.network && _scheduleAutoRetry()) return;
      if (notificationsOn) unawaited(_notify('stop'));
      _fail(switch (error.reason) {
        DownloadFailure.disk => i18n('download_directory_permission_hint'),
        DownloadFailure.integrity => i18n('update_download_integrity_failed'),
        _ => i18n('update_download_failed_resume'),
      });
    } on Object {
      if (_scheduleAutoRetry()) return;
      if (notificationsOn) unawaited(_notify('stop'));
      _fail(i18n('update_download_failed_resume'));
    }
  }

  void _onProgress(int received, int? total) {
    this.received = received;
    this.total = total;
    notifyListeners();
    if (!notificationsOn) return;
    if (total != null && total > 0) {
      final percent = (received * 100 ~/ total).clamp(0, 100);
      if (percent != _notifiedPercent) {
        _notifiedPercent = percent;
        unawaited(
          _notify(
            'progress',
            title: _downloadingTitle,
            percent: percent,
            detail: _progressDetail(received, total, percent),
          ),
        );
      }
    } else if (received - _notifiedBytes >= 256 * 1024) {
      _notifiedBytes = received;
      unawaited(
        _notify('progress', title: _downloadingTitle, percent: -1, detail: _progressDetail(received, null, null)),
      );
    }
  }

  /// `42% · 64.5 MB / 154.2 MB`, or just the received size when the total is unknown.
  String _progressDetail(int received, int? total, int? percent) {
    if (total != null && total > 0) {
      final pct = percent ?? (received * 100 ~/ total).clamp(0, 100);
      return '$pct% · ${_mb(received)} MB / ${_mb(total)} MB';
    }
    if (received > 0) return '${_mb(received)} MB';
    return '';
  }

  /// Retries a network failure with backoff, resuming from the .part file;
  /// the foreground service stays up between attempts. False when the
  /// automatic retries are used up (manual retry remains).
  bool _scheduleAutoRetry() {
    if (_cancel.isCancelled || _autoRetries >= _maxAutoRetries) return false;
    _autoRetries++;
    final delay = Duration(seconds: 2 << (_autoRetries - 1).clamp(0, 4));
    phase = UpdateDownloadPhase.downloading;
    message = i18n('update_download_failed_resume');
    messageIsError = false;
    notifyListeners();
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (!_cancel.isCancelled) unawaited(_run());
    });
    return true;
  }

  void _fail(String message) {
    _retryTimer?.cancel();
    _retryTimer = null;
    phase = UpdateDownloadPhase.failed;
    this.message = message;
    messageIsError = true;
    opening = false;
    notifyListeners();
  }

  /// Sets the status line without changing the phase.
  void setMessage(String? message, {bool isError = false}) {
    this.message = message;
    messageIsError = isError;
    notifyListeners();
  }

  /// Stops the download (what arrived stays for a later resume) and forgets
  /// the session so the next open resumes from the .part file.
  void cancelDownload() {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (notificationsOn) unawaited(_notify('stop'));
    _cancel.cancel();
    if (identical(_task, this)) _task = null;
  }

  /// Android: the system installer (asks for "install unknown apps" first);
  /// Windows: runs the installer; a ZIP or a Linux tarball opens its folder.
  /// True when the installer opened (the dialog closes); false otherwise
  /// (the state line shows why).
  Future<bool> install() async {
    final file = downloaded;
    if (file == null || opening || !canVerify || _cancel.isCancelled) return false;
    if (Platform.isAndroid && file.path.toLowerCase().endsWith('.apk')) {
      var allowed = false;
      try {
        allowed = await SystemAccess.canInstallPackages();
      } on Object {
        allowed = false;
      }
      if (!allowed) {
        AppNavigator.toast(i18n('grant_install_permission'));
        await SystemAccess.openInstallSettings();
        return false;
      }
    }
    final lower = file.path.toLowerCase();
    if (lower.endsWith('.zip') || lower.endsWith('.tar.gz')) {
      await openFolder();
      return false;
    }
    opening = true;
    message = i18n('download_complete_opening');
    messageIsError = false;
    notifyListeners();
    var opened = false;
    try {
      opened = await AppNavigator.openFile(file.path);
    } on Object {
      opened = false;
    }
    if (opened) {
      opening = false;
      notifyListeners();
      return true;
    }
    opening = false;
    openFailed = true;
    message = i18n('download_open_failed');
    messageIsError = true;
    notifyListeners();
    return false;
  }

  Future<void> openFolder() async {
    final file = downloaded;
    if (file == null) return;
    var opened = false;
    try {
      if (Platform.isWindows) {
        await Process.start('explorer.exe', ['/select,', file.path]);
        opened = true;
      } else {
        opened = await AppNavigator.openExternal(Uri.directory(file.parent.path));
      }
    } on Object {
      opened = false;
    }
    if (!opened) {
      message = i18n('download_open_folder_failed', args: {'path': file.parent.path});
      messageIsError = false;
      notifyListeners();
    }
  }

  Future<void> _notify(
    String method, {
    String? title,
    int? percent,
    String? detail,
    String? path,
    String? version,
  }) => _notifyDownload(method, title: title, percent: percent, detail: detail, path: path, version: version);

  String get _downloadingTitle {
    final version = this.version;
    return version == null
        ? i18n('downloading_app', args: {'app': name})
        : i18n('update_downloading_title', args: {'version': version});
  }

  /// The dialog title for the current phase.
  String get titleText {
    final version = this.version;
    return switch (phase) {
      UpdateDownloadPhase.failed => i18n('update_download_incomplete'),
      UpdateDownloadPhase.done => version == null ? name : i18n('update_downloaded_title', args: {'version': version}),
      UpdateDownloadPhase.downloading => _downloadingTitle,
    };
  }

  /// The completed notification's body: the version and exact size.
  String get completeDetail {
    final bytes = file.sizeBytes ?? received;
    final size = bytes > 0 ? ' · ${_mb(bytes)} MB' : '';
    final version = this.version;
    if (version != null && version.trim().isNotEmpty) {
      return '${i18n('update_downloaded_title', args: {'version': version.trim()})}$size';
    }
    return '${i18n('download_complete')}$size';
  }

  static String _mb(int bytes) => (bytes / 1024 / 1024).toStringAsFixed(1);

  /// The dialog's status line.
  String get statusText {
    if (message case final message?) return message;
    if (phase == UpdateDownloadPhase.done) return i18n('download_complete');
    final total = this.total;
    if (total != null && total > 0) return '${_mb(received)} MB / ${_mb(total)} MB';
    if (received > 0) return i18n('downloaded_mb', args: {'mb': _mb(received)});
    return i18n('download_preparing');
  }
}

/// The download dialog of [showUpdateDownload] (3.x `DownloadApkDialog`,
/// docs/A-界面设计/A06-首页和全局/A06.3-全局弹窗): a round icon, a title that follows the state
/// ("正在下载 v…", "v… 已下载", "下载没有完成"), a status line, the progress
/// box with the percentage, and the buttons of the state; the same layout
/// at every width (c10). Back and Esc are the dialog's own cancel or close
/// (c7).
class UpdateDownloadDialog extends ConsumerStatefulWidget {
  /// Creates the dialog for [task].
  const new({required this.task, super.key});

  /// The shared download session shown.
  final UpdateDownloadTask task;

  @override
  ConsumerState<UpdateDownloadDialog> createState() => _UpdateDownloadDialogState();
}

class _UpdateDownloadDialogState extends ConsumerState<UpdateDownloadDialog> with WidgetsBindingObserver {
  UpdateDownloadTask get task => widget.task;
  bool _askingNotifications = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    task.attach();
    task.start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    task.detach();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back in the foreground after a failure: resume automatically
    // instead of waiting for a manual retry tap.
    if (state == AppLifecycleState.resumed && task.phase == UpdateDownloadPhase.failed && task.canVerify) {
      task.autoResumeOnForeground();
    }
  }

  /// Android: before moving a download to the background, gently ask once
  /// for the notification permission when it can still be asked. Refusing
  /// never blocks the download; Android simply drops its notifications.
  Future<void> _askNotificationsOnce() async {
    if (_askingNotifications || !Platform.isAndroid) return;
    _askingNotifications = true;
    try {
      const permissions = SystemPermissions();
      final state = await permissions.notifications();
      if (state != NotificationPermission.askable) return;
      final host = AppNavigator.navigatorContext;
      if (host == null || !host.mounted) return;
      final go = await showPermissionDialog(
        host,
        title: i18n('permission_notification_title'),
        message: i18n('permission_update_download_content'),
        confirm: i18n('permission_go_enable'),
      );
      if (go) await permissions.requestNotifications();
    } on Object {
      // Never hold the download up for a permission question.
    } finally {
      _askingNotifications = false;
    }
  }

  /// Android: the system installer (asks for "install unknown apps" first).
  Future<void> _install() async {
    final opened = await task.install();
    if (opened && mounted) Navigator.of(context).pop();
  }

  /// macOS (A18.2 c10): the downloaded DMG or ZIP selected in a Finder
  /// window, where it is opened and the app dragged into "应用程序".
  Future<void> _revealInFinder() async {
    final file = task.downloaded;
    if (file == null) return;
    if (await revealInFinder(file.path) || !mounted) return;
    task.setMessage(i18n('download_open_folder_failed', args: {'path': file.parent.path}));
  }

  Future<void> _openInBrowser() async {
    final origin = updateDownloadUri(task.file.url);
    if (origin == null) return;
    final opened = await AppNavigator.openExternal(origin);
    if (!opened) AppNavigator.toast(i18n('external_browser_not_opened'));
  }

  /// Stops the download (what arrived stays for a later resume) and closes.
  void _cancelDownload() {
    task.cancelDownload();
    Navigator.of(context).pop();
    AppNavigator.toast(i18n('update_download_paused'));
  }

  /// Closes the dialog and keeps the download running in the background.
  Future<void> _moveToBackground() async {
    if (task.notificationsOn) await _askNotificationsOnce();
    if (!mounted) return;
    Navigator.of(context).pop();
    AppNavigator.toast(i18n('update_download_background'));
  }

  void _close() => Navigator.of(context).pop();

  /// Enter: the state's main button (install, reopen, retry); nothing while
  /// downloading or opening.
  void _mainAction() {
    if (task.opening) return;
    switch (task.phase) {
      case UpdateDownloadPhase.done:
        unawaited(defaultTargetPlatform == TargetPlatform.macOS ? _revealInFinder() : _install());
      case UpdateDownloadPhase.failed:
        if (task.canVerify) unawaited(task.retry());
      case UpdateDownloadPhase.downloading:
        break;
    }
  }

  /// Back and Esc: the dialog's own cancel or close.
  void _onBack() {
    if (task.opening) return;
    if (task.phase == UpdateDownloadPhase.downloading) {
      // Close the dialog, keep downloading in the background.
      unawaited(_moveToBackground());
    } else {
      _close();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: task,
      builder: (context, _) => _buildDialog(context),
    );
  }

  Widget _buildDialog(BuildContext context) {
    final phase = task.phase;
    final messageIsError = task.messageIsError;
    final opening = task.opening;
    final openFailed = task.openFailed;
    final directional = MediaQuery.navigationModeOf(context) == NavigationMode.directional;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final styles = context.textStyles;
    final stacked = MediaQuery.textScalerOf(context).scale(10) >= 10 * updateDownloadStackedScale;
    final error = phase == UpdateDownloadPhase.failed || openFailed;
    final busy = phase == UpdateDownloadPhase.downloading || opening;

    final icon = Container(
      key: const ValueKey('update-download-icon'),
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: (error ? scheme.error : scheme.primary).withValues(alpha: 0.1),
      ),
      alignment: Alignment.center,
      child: busy
          ? SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2.5, color: scheme.primary))
          : Icon(error ? AppIcons.downloadFailed : AppIcons.downloadDone, color: error ? scheme.error : scheme.primary),
    );
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          task.titleText,
          key: const ValueKey('update-download-title'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: styles.t15.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
        ),
        const SizedBox(height: 4),
        Text(
          task.statusText,
          key: const ValueKey('update-download-message'),
          style: styles.t14.copyWith(color: messageIsError ? scheme.error : scheme.onSurfaceVariant),
        ),
      ],
    );
    final progressBox = Builder(
      builder: (context) {
        final total = task.total;
        final value = phase == UpdateDownloadPhase.done
            ? 1.0
            : (total != null && total > 0)
            ? (task.received / total).clamp(0.0, 1.0)
            : (phase == UpdateDownloadPhase.failed ? 0.0 : null);
        final failed = phase == UpdateDownloadPhase.failed;
        final bar = LinearProgressIndicator(
          key: const ValueKey('update-download-bar'),
          value: value,
          minHeight: 8,
          borderRadius: BorderRadius.circular(8),
          backgroundColor: scheme.surfaceContainerHighest,
          color: failed ? scheme.outline : scheme.primary,
        );
        final percent = Text(
          value == null ? '…' : '${(value * 100).round()}%',
          key: const ValueKey('update-download-progress'),
          textAlign: stacked ? TextAlign.start : TextAlign.end,
          style: styles.t14.tabular.copyWith(
            fontWeight: FontWeight.w600,
            color: failed ? scheme.onSurfaceVariant : scheme.primary,
          ),
        );
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.55), width: 0.8),
          ),
          child: stacked
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [bar, const SizedBox(height: 8), percent],
                )
              : Row(
                  children: [
                    Expanded(child: bar),
                    const SizedBox(width: 16),
                    SizedBox(width: 48, child: percent),
                  ],
                ),
        );
      },
    );

    final close = TextButton(
      key: const ValueKey('update-download-close'),
      style: TextButton.styleFrom(foregroundColor: scheme.onSurfaceVariant),
      onPressed: _close,
      child: Text(i18n('close')),
    );
    final List<Widget> leading;
    final List<Widget> trailing;
    switch (phase) {
      case UpdateDownloadPhase.downloading:
        leading = [
          TextButton(
            key: const ValueKey('update-download-cancel'),
            onPressed: _cancelDownload,
            child: Text(i18n('cancel')),
          ),
        ];
        trailing = [
          FilledButton(
            key: const ValueKey('update-download-background'),
            autofocus: directional,
            onPressed: () => unawaited(_moveToBackground()),
            child: Text(i18n('background_download')),
          ),
        ];
      case UpdateDownloadPhase.failed:
        leading = [close];
        trailing = [
          TextButton(
            key: const ValueKey('update-download-browser'),
            autofocus: directional && !task.canVerify,
            onPressed: () => unawaited(_openInBrowser()),
            child: Text(i18n('update_open_in_browser')),
          ),
          if (task.canVerify)
            FilledButton.icon(
              key: const ValueKey('update-download-retry'),
              autofocus: directional,
              onPressed: () => unawaited(task.retry()),
              icon: const Icon(AppIcons.retry, size: 18),
              label: Text(i18n('retry')),
            ),
        ];
      case UpdateDownloadPhase.done when opening:
        leading = const [];
        trailing = [
          FilledButton.icon(
            key: const ValueKey('update-download-opening'),
            onPressed: null,
            icon: const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            label: Text(i18n('update_opening')),
          ),
        ];
      case UpdateDownloadPhase.done when openFailed:
        leading = [close];
        trailing = [
          FilledButton.icon(
            key: const ValueKey('update-download-install'),
            autofocus: directional,
            onPressed: () => unawaited(_install()),
            icon: const Icon(AppIcons.install, size: 18),
            label: Text(i18n('download_open_again')),
          ),
        ];
      case UpdateDownloadPhase.done when defaultTargetPlatform == TargetPlatform.macOS:
        leading = [close];
        trailing = [
          FilledButton.icon(
            key: const ValueKey('update-download-reveal'),
            autofocus: directional,
            onPressed: () => unawaited(_revealInFinder()),
            icon: const Icon(AppIcons.openFolder, size: 18),
            label: Text(i18n('show_in_finder')),
          ),
        ];
      case UpdateDownloadPhase.done:
        leading = [close];
        trailing = [
          TextButton(
            key: const ValueKey('update-download-folder'),
            onPressed: () => unawaited(task.openFolder()),
            child: Text(i18n('open_folder')),
          ),
          FilledButton.icon(
            key: const ValueKey('update-download-install'),
            autofocus: directional,
            onPressed: () => unawaited(_install()),
            icon: const Icon(AppIcons.install, size: 18),
            label: Text(i18n('install')),
          ),
        ];
    }
    final actions = stacked
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final button in [...trailing.reversed, ...leading]) ...[const SizedBox(height: 8), button],
            ],
          )
        : Row(
            children: [
              ...leading,
              // At the right, wrapping to a second line with a large font.
              Expanded(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: trailing,
                ),
              ),
            ],
          );

    return DialogButtonsTheme(
      child: DialogKeys(
        autofocus: !directional,
        onEnter: _mainAction,
        // Not closed by a tap outside, so the route gives it no Esc.
        onEscape: _onBack,
        child: PopScope<Object?>(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _onBack();
          },
          child: Dialog(
            key: const ValueKey('update-download-dialog'),
            insetPadding: const EdgeInsets.all(appDialogMargin),
            clipBehavior: Clip.none,
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            shape: const RoundedRectangleBorder(borderRadius: AppRadii.dialog),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: GlassSurface(
                radius: AppRadii.dialogRadius,
                tint: scheme.surfaceContainerHigh,
                opacity: theme.brightness == Brightness.dark ? 0.90 : 0.88,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (stacked) ...[
                        Align(alignment: Alignment.centerLeft, child: icon),
                        const SizedBox(height: 12),
                        heading,
                      ] else
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            icon,
                            const SizedBox(width: 16),
                            Expanded(child: heading),
                          ],
                        ),
                      const SizedBox(height: 20),
                      progressBox,
                      const SizedBox(height: 8),
                      actions,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const MethodChannel _finder = MethodChannel('swipe_flow/finder');

/// Selects [path] in a Finder window (macOS, native `swipe_flow/finder`);
/// false when it could not (tests replace the channel).
Future<bool> revealInFinder(String path) async {
  try {
    return await _finder.invokeMethod<bool>('reveal', {'path': path}) ?? false;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}
