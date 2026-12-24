part of 'settings.dart';

abstract final class _AppSettings {
  // ---- app (app_settings_controller.dart:42-69) ----

  /// 3.x stored it but nothing outside the settings page read it.
  static const autoRefreshTime = IntSetting('autoRefreshTime', section: 'app', defaultValue: 3);

  /// Compact cards on the follow page.
  static const enableDenseFavorites = BoolSetting('enableDenseFavorites', section: 'app', defaultValue: true);

  /// Keep playing in the background.
  static const enableBackgroundPlay = BoolSetting('enableBackgroundPlay', section: 'app', defaultValue: false);

  /// Pause desktop playback only while the native window is minimized.
  /// Occlusion and focus changes do not pause; off by default.
  static const desktopPauseWhenMinimized = BoolSetting(
    'desktopPauseWhenMinimized',
    section: 'app',
    defaultValue: false,
  );

  /// Away from the app with background play on, only the sound plays (the
  /// video decoder stops); back, the picture returns (O01.3). New in v4,
  /// off: the video goes on decoding as before.
  static const backgroundAudioOnly = BoolSetting('backgroundAudioOnly', section: 'app', defaultValue: false);

  /// Away from the app the room's danmaku connection closes; back, it
  /// connects again (O01.3). New in v4, off: connected as before.
  static const backgroundPauseDanmaku = BoolSetting('backgroundPauseDanmaku', section: 'app', defaultValue: false);

  /// Closing the system picture-in-picture window pauses a room that would
  /// play on in the background (O01.3). New in v4, off: it plays on as
  /// before.
  static const pauseOnPipClose = BoolSetting('pauseOnPipClose', section: 'app', defaultValue: false);

  /// Sleep timer for audio streams.
  static const enableAsmrSleepMode = BoolSetting('enableAsmrSleepMode', section: 'app', defaultValue: false);

  /// Sleep timer length in minutes (1 minute .. 1 year).
  static const asmrSleepMinutes = IntSetting('asmrSleepMinutes', section: 'app', defaultValue: 60, min: 1, max: 525600);

  /// Follow the device orientation in the player.
  static const enableRotateScreen = BoolSetting('enableRotateScreen', section: 'app', defaultValue: false);

  /// Keep the screen on while playing.
  static const enableScreenKeepOn = BoolSetting('enableScreenKeepOn', section: 'app', defaultValue: true);

  /// Check for updates on start.
  static const enableAutoCheckUpdate = BoolSetting('enableAutoCheckUpdate', section: 'app', defaultValue: true);

  /// When the automatic update check last ran (epoch milliseconds, 0 =
  /// never); the check is rate-limited to once per interval. A choice of
  /// this device, so backups do not carry it.
  static const lastAutoUpdateCheckAt = IntSetting(
    'lastAutoUpdateCheckAt',
    section: 'app',
    defaultValue: 0,
    min: 0,
    scope: SettingScope.internal,
  );

  /// Legacy preference retained for backup compatibility; updates now always use GitHub.
  static const useGitHubOriginForUpdates = BoolSetting(
    'useGitHubOriginForUpdates',
    section: 'app',
    defaultValue: false,
  );

  /// New (docs/A-界面设计/A06-首页和全局/A06.3-全局弹窗 c4): the version the user asked not to be
  /// reminded of ("不再提醒这个版本"); the start-up check stays quiet for it
  /// and speaks again for a newer one. Empty: none. A choice of this device,
  /// so backups do not carry it.
  static const skippedUpdateVersion = StringSetting(
    'skippedUpdateVersion',
    section: 'app',
    defaultValue: '',
    scope: SettingScope.internal,
  );

  /// Enter full screen when a room opens.
  static const enableFullScreenDefault = BoolSetting('enableFullScreenDefault', section: 'app', defaultValue: false);

  /// Switch an ended or unrecoverable live room to another online follow.
  static const autoSwitchLiveFollows = BoolSetting('autoSwitchLiveFollows', section: 'app', defaultValue: false);

  /// Revalidate offline/unknown follows after the current live input fails.
  static const autoSwitchProbeAllFollows = BoolSetting(
    'autoSwitchProbeAllFollows',
    section: 'app',
    defaultValue: false,
  );

  /// Optional second-level candidate source; a new/updated install stops by default.
  static const autoSwitchFallback = JsonSetting('autoSwitchFallback', section: 'app', defaultValue: {'mode': 'stop'});

  /// Per-source finite candidate budget; zero checks the entire current list.
  static const autoSwitchCandidateLimit = IntSetting(
    'autoSwitchCandidateLimit',
    section: 'app',
    defaultValue: 20,
    min: 0,
    max: 10000,
  );

  /// Verified open-on-live ordering and stable-view preferences, without arming rules.
  static const roomLiveOpenPolicy = JsonSetting(
    'roomLiveOpenPolicy',
    section: 'app',
    defaultValue: {'order': 'forward', 'keyword': '', 'priorityTag': '', 'holdSeconds': 30},
  );

  /// Opt-in simultaneous audio in multiview; each cell keeps its room volume.
  static const multiviewMixAudio = BoolSetting('multiviewMixAudio', section: 'app', defaultValue: false);

  /// Optional full-screen multiview chrome hiding; upgrades retain visible controls.
  static const multiviewAutoHideControls = BoolSetting(
    'multiviewAutoHideControls',
    section: 'app',
    defaultValue: false,
  );

  /// Physical corner of the full-screen controls, independent of video layout.
  static const multiviewControlsCorner = StringSetting(
    'multiviewControlsCorner',
    section: 'app',
    defaultValue: 'topLeft',
    allowed: {'topLeft', 'topRight', 'bottomLeft', 'bottomRight'},
  );

  /// Remembered display, empty for the current screen, unset before selection.
  static const multiviewProjectionDisplay = StringSetting(
    'multiviewProjectionDisplay',
    section: 'app',
    defaultValue: 'unset',
  );

  /// TV view geometry is local to this device, independent from desktop state.
  static const tvMultiviewLayout = StringSetting(
    'tvMultiviewLayout',
    section: 'app',
    defaultValue: 'dual',
    scope: SettingScope.internal,
    allowed: {'single', 'dual', 'stacked', 'quad', 'focus', 'vertical'},
  );

  /// Show the splash page.
  static const showSplashPage = BoolSetting('showSplashPage', section: 'app', defaultValue: true);

  /// Display refresh-rate policy. A 3.x install without it derives it from
  /// the retired `enableHighRefreshRate` switch (see the migration).
  static const refreshRateMode = StringSetting(
    'refreshRateMode',
    section: 'app',
    defaultValue: 'powerSaving',
    allowed: {'powerSaving', 'balanced', 'performance'},
  );

  /// While a stream plays, ask for a display refresh rate that is a whole
  /// multiple of its frame rate (U.2i; new in v4, so no 3.x key).
  static const matchVideoFrameRate = BoolSetting('matchVideoFrameRate', section: 'app', defaultValue: true);

  /// Prefer real online counts over popularity where a platform has both.
  static const preferRealOnlineCounts = BoolSetting('preferRealOnlineCounts', section: 'app', defaultValue: false);

  /// Platforms whose real online count is preferred.
  static const realOnlinePlatforms = StringListSetting(
    'realOnlinePlatforms',
    section: 'app',
    defaultValue: [SiteIds.douyin, SiteIds.twitch],
  );

  /// Bottom-menu entries, in order.
  static const savedMenuIds = StringListSetting(
    'savedMenuIds',
    section: 'app',
    defaultValue: ['favorites', 'popular', 'areas', 'record'],
  );

  /// Multi-view entry.
  static const enableMultiView = BoolSetting('enableMultiView', section: 'app', defaultValue: true);

  /// "Open in new window" entry (Windows).
  static const enableNewWindowPlay = BoolSetting('enableNewWindowPlay', section: 'app', defaultValue: true);

  /// New (docs/A-界面设计/A18-苹果平台界面/A18.2-macOS差异设计 c7, K2): the Mac's menu bar icon;
  /// off leaves the Dock icon, recording goes on.
  static const showMenuBarIcon = BoolSetting('showMenuBarIcon', section: 'app', defaultValue: true);

  /// New (unified rule "受限……"): discovery pages hide rooms that cannot
  /// be played; on shows them. Follows and search always show them.
  static const showUnplayableInDiscover = BoolSetting('showUnplayableInDiscover', section: 'app', defaultValue: false);

  /// New (F.0a): on start and one second after the app comes back, a share
  /// code on the clipboard is offered as "enter the room" (3.x always
  /// looked and had no switch).
  static const detectClipboardRooms = BoolSetting('detectClipboardRooms', section: 'app', defaultValue: true);

  /// New (UPGRADES 8-3): Twitch directory languages; empty = no filter.
  /// [twitchLegacyLanguages] is 3.x's fixed filter, offered as a preset.
  static const twitchLanguages = StringListSetting('twitchLanguages', section: 'app', defaultValue: []);

  /// 3.x's Twitch language filter (Chinese and Korean streams only).
  static const List<String> twitchLegacyLanguages = ['zh', 'ko'];

  /// Optional TMDB API key (v3 key or v4 Read Access Token) for TVBox
  /// poster scraping; empty uses only the free keyless sources. Kept in
  /// settings so it follows backups and can be cleared in one tap.
  static const tmdbApiKey = StringSetting('tmdbApiKey', section: 'app', defaultValue: '');

  /// Android's system-wide animated floating mascot overlay (6.2.1+6037);
  /// off by default: it floats over other apps and needs the overlay
  /// permission when turned on.
  static const floatingMascotEnabled = BoolSetting(
    'floatingMascotEnabled',
    section: 'app',
    defaultValue: false,
  );

  /// Which mascot the floating overlay shows: `pink` (粉发小女孩), `cat`
  /// (玻璃耳机小猫) or `cycle` (both take turns every 3 minutes).
  static const floatingMascotStyle = StringSetting(
    'floatingMascotStyle',
    section: 'app',
    defaultValue: 'cycle',
    allowed: {'pink', 'cat', 'cycle'},
  );

  /// Size of the floating overlay in dp (6.2.1+6038): 48..120, 72 by default.
  static const floatingMascotSize = IntSetting(
    'floatingMascotSize',
    section: 'app',
    defaultValue: 72,
    min: 48,
    max: 120,
  );

  /// New (6.2.1+6039): one cookie per cloud drive shared by every TVBox
  /// subscription; when the drive rotates `__puus` the new cookie replaces
  /// the old one immediately. Local only: cookies are credentials and never
  /// go into backups.
  static const panSharedCookieEnabled = BoolSetting(
    'panSharedCookieEnabled',
    section: 'app',
    defaultValue: true,
    scope: SettingScope.local,
  );

  /// Quark cloud drive Cookie for TVBox share playback (6.2.1+6039), local only.
  static const quarkCookie = StringSetting(
    'quarkCookie',
    section: 'app',
    defaultValue: '',
    scope: SettingScope.local,
  );

  /// UC cloud drive Cookie for TVBox share playback (6.2.1+6039), local only.
  static const ucCookie = StringSetting(
    'ucCookie',
    section: 'app',
    defaultValue: '',
    scope: SettingScope.local,
  );

  /// Baidu cloud drive Cookie (contains BDUSS) for TVBox share playback (6.2.1+6039), local only.
  static const baiduCookie = StringSetting(
    'baiduCookie',
    section: 'app',
    defaultValue: '',
    scope: SettingScope.local,
  );

  /// China Mobile cloud drive Authorization or Cookie for TVBox share playback (6.2.1+6039), local only.
  static const mobile139Cookie = StringSetting(
    'mobile139Cookie',
    section: 'app',
    defaultValue: '',
    scope: SettingScope.local,
  );

  // ---- favorite (favorite_room_controller.dart:16-24) ----

  /// Platforms shown on the home tabs, in order.
  static const hotAreasList = StringListSetting('hotAreasList', section: 'favorite', defaultValue: SiteIds.supported);

  /// The platform opened first.
  static const preferPlatform = StringSetting('preferPlatform', section: 'favorite', defaultValue: SiteIds.bilibili);

  // ---- history (history_controller.dart:8-15) ----

  /// History entries kept; 0 keeps everything; a negative count reads 50
  /// (3.x `normalizeHistoryLimit`, history_controller.dart:11-15; J01.3).
  static const historyLimit = IntSetting(
    'historyLimit',
    section: 'history',
    defaultValue: 50,
    min: 0,
    resetOutOfRange: true,
  );

  /// Explicit device-local opt-in; backups cannot enable watching records.
  static const watchJournalEnabled = BoolSetting(
    'localWatchJournalEnabled',
    section: 'history',
    defaultValue: false,
    scope: SettingScope.local,
  );

  /// Collect successful playback starts when the local journal is enabled.
  static const watchJournalStarts = BoolSetting(
    'localWatchJournalStarts',
    section: 'history',
    defaultValue: true,
    scope: SettingScope.local,
  );

  /// Collect local playback ownership stops when the journal is enabled.
  static const watchJournalStops = BoolSetting(
    'localWatchJournalStops',
    section: 'history',
    defaultValue: true,
    scope: SettingScope.local,
  );

  // ---- log (new; 3.x's switch lasted one session) ----

  /// Write the app log to a file.
  static const enableLocalLog = BoolSetting('enableLocalLog', section: 'log', defaultValue: false);

  /// The lowest level the log keeps: `debug`, `info`, `warning` or `error`.
  static const logLevel = StringSetting(
    'logLevel',
    section: 'log',
    defaultValue: 'info',
    allowed: {'debug', 'info', 'warning', 'error'},
  );

  // ---- accounts, outside the cookie secrets ----

  /// Bilibili user id of the stored cookie (not secret).
  static const bilibiliUid = IntSetting(
    'bilibiliUid',
    section: 'cookie',
    defaultValue: 0,
    scope: SettingScope.internal,
  );

  // ---- internal ----

  /// The LAN-sync device id 3.x generated (remote_sync_service.dart:134).
  static const remoteSyncDeviceId = StringSetting(
    'remote_sync_device_id',
    section: 'meta',
    defaultValue: '',
    scope: SettingScope.internal,
  );

  static const List<Setting<Object>> appCore = [
    autoRefreshTime,
    enableDenseFavorites,
    enableBackgroundPlay,
    desktopPauseWhenMinimized,
    backgroundAudioOnly,
    backgroundPauseDanmaku,
    pauseOnPipClose,
    enableAsmrSleepMode,
    asmrSleepMinutes,
    enableRotateScreen,
    enableScreenKeepOn,
    enableAutoCheckUpdate,
    lastAutoUpdateCheckAt,
    useGitHubOriginForUpdates,
    skippedUpdateVersion,
    enableFullScreenDefault,
    autoSwitchLiveFollows,
    autoSwitchProbeAllFollows,
    autoSwitchFallback,
    autoSwitchCandidateLimit,
    roomLiveOpenPolicy,
    multiviewMixAudio,
    multiviewAutoHideControls,
    multiviewControlsCorner,
    multiviewProjectionDisplay,
    tvMultiviewLayout,
    showSplashPage,
    refreshRateMode,
    matchVideoFrameRate,
    preferRealOnlineCounts,
    realOnlinePlatforms,
    savedMenuIds,
    enableMultiView,
    enableNewWindowPlay,
    showMenuBarIcon,
    showUnplayableInDiscover,
    detectClipboardRooms,
    twitchLanguages,
    tmdbApiKey,
    floatingMascotEnabled,
    floatingMascotStyle,
    floatingMascotSize,
    panSharedCookieEnabled,
    quarkCookie,
    ucCookie,
    baiduCookie,
    mobile139Cookie,
    hotAreasList,
    preferPlatform,
    historyLimit,
    watchJournalEnabled,
    watchJournalStarts,
    watchJournalStops,
  ];

  static const List<Setting<Object>> meta = [enableLocalLog, logLevel, bilibiliUid, remoteSyncDeviceId];
}
