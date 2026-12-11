import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core.dart';
import 'native_bridge.dart';

const _openCodeGo = 'opencode-go';
const _openCodeGoSourcePin = 'source:$_openCodeGo';

typedef _Source = ({
  String provider,
  String label,
  String scope,
  String unavailable,
});

// Usage pinned by its source because the report does not identify an account.
const _sources = <String, _Source>{
  _openCodeGoSourcePin: (
    provider: _openCodeGo,
    label: 'OpenCode Go · 來源用量',
    scope: '只顯示 OMP 目前回報的唯一一組 OpenCode Go 用量，不綁定個別帳號。',
    unavailable: '沒有唯一一組可用的 OpenCode Go 用量，已保留來源 pin。',
  ),
  agySourceKey: (
    provider: 'google-antigravity',
    label: 'Antigravity · 來源用量',
    scope: '只顯示 agy CLI 目前登入帳號的 Antigravity 用量，不綁定個別帳號。',
    unavailable: '目前沒有 agy 回報的 Antigravity 用量，已保留來源 pin。',
  ),
};

const providerNames = <String, String>{
  'anthropic': 'Claude',
  'openai-codex': 'Codex',
  'google-antigravity': 'Antigravity',
  'xai-oauth': 'Grok',
  'cursor': 'Cursor',
  _openCodeGo: 'OpenCode Go',
};

String providerName(String id) => providerNames[id] ?? id;

String ageText(DateTime? timestamp, DateTime now) {
  if (timestamp == null) return '更新時間未知';
  final age = now.difference(timestamp);
  if (age.isNegative) return '來源時間在未來';
  if (age.inMinutes == 0) return '不到 1 分鐘前';
  if (age.inHours == 0) return '${age.inMinutes} 分鐘前';
  if (age.inDays == 0) return '${age.inHours} 小時前';
  return '${age.inDays} 天前';
}

String _countdownText(Duration remaining) {
  final minutes = (remaining.inMicroseconds / Duration.microsecondsPerMinute)
      .ceil();
  final hours = minutes ~/ 60;
  final days = hours ~/ 24;
  if (remaining < const Duration(minutes: 1)) return '不到 1 分鐘';
  if (minutes < 60) return '$minutes分';
  if (hours < 24) {
    return '$hours時${minutes % 60 == 0 ? '' : '${minutes % 60}分'}';
  }
  return '$days天${hours % 24 == 0 ? '' : '${hours % 24}時'}';
}

class UsageController extends ChangeNotifier {
  UsageController({AppStorage? storage, DesktopBridge? desktop})
    : storage = storage ?? AppStorage(),
      desktop = desktop ?? DesktopBridge() {
    this.desktop.onEvent = _onDesktopEvent;
  }

  final AppStorage storage;
  final DesktopBridge desktop;
  Preferences preferences = Preferences();
  UsageSnapshot? snapshot;
  bool initialized = false;
  bool loading = false;
  String? error;
  String? storageError;
  DateTime now = DateTime.now();
  DateTime? lastRequest;
  DateTime? nextRefresh;
  bool preferencesWritable = true;
  LaunchAtLoginStatus? launchAtLoginStatus;
  String? launchAtLoginError;
  bool changingLaunchAtLogin = false;
  final Map<String, UsageSnapshot> _cache = {};
  final Map<String, UsageAccount> _lastKnownAccounts = {};
  AgentAdapter? _adapter;
  Timer? _pollTimer;
  Timer? _clockTimer;
  Future<void>? _inFlight;
  int _generation = 0;
  bool _disposed = false;

  List<String> get agentIds => const ['omp'];
  String get profile => _adapter?.profile ?? 'default';
  String? get executablePath =>
      _adapter is OmpAdapter ? (_adapter as OmpAdapter).executablePath : null;
  String? get agyExecutablePath => _adapter is OmpAdapter
      ? (_adapter as OmpAdapter).agyExecutablePath
      : null;

  Future<void> initialize({bool open = false}) async {
    try {
      preferences = await storage.loadPreferences();
    } catch (_) {
      preferencesWritable = false;
      storageError = '無法讀取顯示設定。原檔案未覆寫；請修復檔案或明確重設設定。';
    }
    await reloadLaunchAtLogin();
    if (!agentIds.contains(preferences.selectedAgent)) {
      storageError = '此版本僅支援 OMP；儲存的 agent 目前不可用，未自動切換。';
      initialized = true;
      _changed();
      await desktop.ready(open: true);
      return;
    }
    _createAdapter();
    try {
      snapshot = await storage.loadSnapshot(preferences.selectedAgent);
      if (snapshot != null) _remember(snapshot!);
    } catch (_) {
      storageError = '無法讀取用量快取，將重新向 OMP 查詢；原始來源時間不會重設。';
    }
    initialized = true;
    _changed();
    await _publishMenu();
    await desktop.ready(open: open || preferences.pins.isEmpty);
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      now = DateTime.now();
      _changed();
      unawaited(_publishMenu());
    });
    unawaited(refresh());
  }

  void _createAdapter() {
    _adapter = OmpAdapter(
      executable: preferences.ompPath.trim().isEmpty
          ? null
          : preferences.ompPath.trim(),
    );
  }

  Future<void> _onDesktopEvent(String event) async {
    if (_disposed) return;
    if (event == 'desktop.terminating') {
      _generation++;
      _adapter?.cancel();
      _pollTimer?.cancel();
      _clockTimer?.cancel();
      final pending = _inFlight;
      if (pending != null) {
        await pending.timeout(const Duration(seconds: 1), onTimeout: () {});
      }
      dispose();
      return;
    }
    now = DateTime.now();
    if (event == 'desktop.wake' || event == 'desktop.refresh') {
      await refresh();
    }
    if (event == 'desktop.settingsOpened') await reloadLaunchAtLogin();
    _changed();
  }

  Future<void> reloadLaunchAtLogin() async {
    if (changingLaunchAtLogin || _disposed) return;
    try {
      launchAtLoginStatus = await desktop.launchAtLoginStatus();
      launchAtLoginError = null;
    } catch (failure) {
      launchAtLoginStatus = null;
      launchAtLoginError = _loginItemError(failure);
    }
    _changed();
  }

  Future<bool> setLaunchAtLogin(bool enabled) async {
    if (changingLaunchAtLogin || _disposed) return false;
    changingLaunchAtLogin = true;
    launchAtLoginError = null;
    _changed();
    var saved = false;
    try {
      launchAtLoginStatus = await desktop.setLaunchAtLogin(enabled);
      saved = true;
    } catch (failure) {
      launchAtLoginError = _loginItemError(failure);
      try {
        launchAtLoginStatus = await desktop.launchAtLoginStatus();
      } catch (_) {
        launchAtLoginStatus = null;
      }
    } finally {
      changingLaunchAtLogin = false;
      _changed();
    }
    return saved;
  }

  Future<void> openLoginItemSettings() async {
    try {
      await desktop.openLoginItemSettings();
    } catch (failure) {
      launchAtLoginError = _loginItemError(failure);
      _changed();
    }
  }

  String _loginItemError(Object failure) {
    final detail = failure is PlatformException ? failure.message : null;
    return '無法讀取或變更開機自動啟動。${detail ?? '請稍後重試。'}';
  }

  void _remember(UsageSnapshot value) {
    _cache[preferences.selectedAgent] = value;
    for (final account in value.accounts) {
      _lastKnownAccounts[account.key] = account;
    }
  }

  Future<void> refresh() {
    if (_inFlight != null) return _inFlight!;
    if (_adapter == null || _disposed) return Future.value();
    final generation = _generation;
    final adapter = _adapter!;
    _pollTimer?.cancel();
    nextRefresh = null;
    loading = true;
    lastRequest = DateTime.now();
    error = null;
    _changed();
    final work = _fetch(adapter, generation);
    _inFlight = work;
    return work;
  }

  Future<void> _fetch(AgentAdapter adapter, int generation) async {
    try {
      final value = await adapter.fetch();
      if (_disposed || generation != _generation) return;
      snapshot = value;
      now = DateTime.now();
      _remember(value);
      try {
        await storage.saveSnapshot(preferences.selectedAgent, value);
      } catch (_) {
        storageError = '最新用量已讀取，但無法儲存本機快取。';
      }
    } catch (failure) {
      if (_disposed || generation != _generation) return;
      error = _safeMessage(failure);
    } finally {
      if (!_disposed && generation == _generation) {
        loading = false;
        _inFlight = null;
        _scheduleRefresh();
        _changed();
        await _publishMenu();
      }
    }
  }

  void _scheduleRefresh() {
    _pollTimer?.cancel();
    final interval = Duration(minutes: preferences.refreshIntervalMinutes);
    now = DateTime.now();
    nextRefresh = now.add(interval);
    _pollTimer = Timer(interval, () => unawaited(refresh()));
  }

  String _safeMessage(Object failure) {
    final message = failure.toString();
    if (message.startsWith('Exception: ')) return message.substring(11);
    if (message.startsWith('FormatException: ')) return message.substring(17);
    return 'OMP 查詢失敗。請確認 CLI 路徑、網路與 OMP 內的登入狀態。';
  }

  Future<bool> applyPreferences(
    Preferences next, {
    bool resetUnreadable = false,
  }) async {
    if (!preferencesWritable && !resetUnreadable) {
      storageError = '原設定無法讀取，請先明確重設；未覆寫原檔案。';
      _changed();
      return false;
    }
    if (!agentIds.contains(next.selectedAgent)) {
      error = '此版本僅支援 OMP。';
      _changed();
      return false;
    }
    try {
      if (resetUnreadable) {
        await storage.resetPreferences(next);
      } else {
        await storage.savePreferences(next);
      }
    } catch (_) {
      storageError = '顯示設定儲存失敗，變更未套用。請確認 Application Support 的權限。';
      _changed();
      return false;
    }
    final sourceChanged =
        next.selectedAgent != preferences.selectedAgent ||
        next.ompPath != preferences.ompPath;
    final intervalChanged =
        next.refreshIntervalMinutes != preferences.refreshIntervalMinutes;
    preferences = next;
    preferencesWritable = true;
    storageError = null;
    if (sourceChanged) {
      _generation++;
      _adapter?.cancel();
      _pollTimer?.cancel();
      _inFlight = null;
      loading = false;
      snapshot = _cache[next.selectedAgent];
      error = null;
      _createAdapter();
    } else if (intervalChanged && !loading && _adapter != null) {
      _scheduleRefresh();
    }
    _changed();
    await _publishMenu();
    if (sourceChanged) unawaited(refresh());
    return true;
  }

  Future<bool> resetUnreadablePreferences() =>
      applyPreferences(Preferences(), resetUnreadable: true);

  UsageAccount? findAccount(String key) {
    for (final account in snapshot?.accounts ?? const <UsageAccount>[]) {
      if (account.key == key) return account;
    }
    return null;
  }

  UsageAccount? _sourceAccount(String key) {
    // agy reports only the account its CLI has signed in, whereas OMP may report
    // several OpenCode Go subscriptions, none of which then stands for the source.
    if (key == agySourceKey) return findAccount(key);
    if (key != _openCodeGoSourcePin) return null;
    UsageAccount? source;
    for (final account in snapshot?.accounts ?? const <UsageAccount>[]) {
      if (account.provider != _openCodeGo ||
          account.disabled ||
          account.limits.isEmpty) {
        continue;
      }
      if (source != null) return null;
      source = account;
    }
    return source;
  }

  Iterable<MapEntry<String, UsageAccount>> pinTargets(
    Iterable<UsageAccount> accounts,
  ) sync* {
    for (final account in accounts) {
      if (account.identityKnown) yield MapEntry(account.key, account);
    }
    for (final key in _sources.keys) {
      final source = _sourceAccount(key);
      if (source != null) yield MapEntry(key, source);
    }
  }

  UsageAccount? findPinAccount(String key) =>
      _sources.containsKey(key) ? _sourceAccount(key) : findAccount(key);

  String pinTargetLabel(
    String key,
    UsageAccount? account, {
    Preferences? settings,
  }) {
    final source = _sources[key];
    if (source != null) {
      return account == null ? '${source.label}（目前不可用）' : source.label;
    }
    if (account == null) return '原帳號目前不可用';
    final provider = providerName(account.provider);
    final label = accountLabel(account, settings: settings);
    return label.isEmpty ? provider : '$provider · $label';
  }

  String accountLabel(UsageAccount account, {Preferences? settings}) {
    final prefs = settings ?? preferences;
    final alias = prefs.accountPreferences[account.key]?.alias.trim() ?? '';
    final email = account.email;
    if (email != null && email.isNotEmpty) {
      return alias.isEmpty ? email : '$alias · $email';
    }
    if (alias.isNotEmpty) return alias;
    return account.accountId ?? '';
  }

  bool _observationStale(DateTime? fetchedAt) =>
      fetchedAt == null ||
      now.difference(fetchedAt).inMinutes >= 10 ||
      now.isBefore(fetchedAt);

  bool accountStale(UsageAccount account) =>
      _observationStale(account.fetchedAt);

  String limitStatus(UsageAccount account, UsageLimit? limit) {
    if (account.disabled || account.issue != null || error != null) {
      return 'error';
    }
    if (limit == null) return 'missing';
    if (_observationStale(limit.fetchedAt ?? account.fetchedAt) ||
        limit.resetState(now) == ResetState.due) {
      return 'stale';
    }
    return limit.status == 'ok' ? 'ok' : 'error';
  }

  List<UsageAccount> orderedAccounts({Preferences? settings}) {
    final prefs = settings ?? preferences;
    final accounts = List<UsageAccount>.of(snapshot?.accounts ?? const []);
    final order = {
      for (var i = 0; i < prefs.accountOrder.length; i++)
        prefs.accountOrder[i]: i,
    };
    final sourceOrder = {
      for (var i = 0; i < accounts.length; i++) accounts[i].key: i,
    };
    accounts.sort((a, b) {
      final aIndex = order[a.key];
      final bIndex = order[b.key];
      if (aIndex != null || bIndex != null) {
        return (aIndex ?? 1 << 30).compareTo(bIndex ?? 1 << 30);
      }
      return sourceOrder[a.key]!.compareTo(sourceOrder[b.key]!);
    });
    return accounts;
  }

  Map<String, Object?> pinView(PinPreference pin, {Preferences? settings}) {
    final prefs = settings ?? preferences;
    final source = _sources[pin.accountKey];
    final account = findPinAccount(pin.accountKey);
    final known =
        account ?? (source == null ? _lastKnownAccounts[pin.accountKey] : null);
    final label = source != null || known == null
        ? ''
        : accountLabel(known, settings: prefs);
    final providerLabel = source != null || known == null
        ? null
        : providerName(known.provider);
    final title =
        source?.label ??
        (label.isNotEmpty ? label : providerLabel ?? '目前找不到帳號');
    final layers = <Map<String, Object?>>[];
    final tooltip = <String>[
      title,
      ?source?.scope,
      if (label.isNotEmpty) ?providerLabel,
    ];
    UsageLimit? findLimit(PinMetric? metric) {
      if (metric == null) return null;
      for (final limit in account?.limits ?? const <UsageLimit>[]) {
        if (limit.id == metric.limitId) return limit;
      }
      return null;
    }

    String channelStatus(UsageLimit? limit, bool hasValue) {
      if (account == null) return 'missing';
      final status = limitStatus(account, limit);
      return status == 'ok' && !hasValue ? 'missing' : status;
    }

    void describe(
      String row,
      String channel,
      PinMetric metric,
      UsageLimit? limit,
      String value,
      String status,
    ) {
      final mode = switch (metric.mode) {
        LayerMode.remaining => '剩餘配額',
        LayerMode.used => '已用配額',
        LayerMode.reset => '重置倒數',
      };
      final resetNote =
          metric.mode == LayerMode.reset &&
              limit?.resetState(now) == ResetState.notStarted
          ? ' · 尚未開始計時'
          : '';
      tooltip.add(
        '$row · $channel · ${limit == null ? '原窗口不可用' : account!.limitLabel(limit)} · $mode：'
        '$value$resetNote${status == 'ok' ? '' : ' · $status'}'
        '${limit != null && limit.status != 'ok' ? ' · 來源狀態：${limit.status}' : ''}'
        ' · ${ageText(limit?.fetchedAt ?? account?.fetchedAt, now)}',
      );
    }

    final rows = [pin.top, pin.bottom];
    for (var index = 0; index < rows.length; index++) {
      final layer = rows[index];
      if (layer == null || layer.isEmpty) continue;
      final row = index == 0 ? '上層' : '下層';
      String? text;
      double? fraction;
      final textMetric = layer.text;
      if (textMetric != null) {
        final limit = findLimit(textMetric);
        text =
            limit?.valueText(
              textMetric.mode,
              now,
              raw: prefs.rawValues,
              compactReset: true,
            ) ??
            '無資料';
        final status = channelStatus(
          limit,
          textMetric.mode == LayerMode.reset
              ? limit != null && limit.resetState(now) != ResetState.unknown
              : text != '無資料',
        );
        final detail = textMetric.mode == LayerMode.reset
            ? limit?.valueText(textMetric.mode, now) ?? text
            : text;
        describe(row, '文字', textMetric, limit, detail, status);
      }
      final barMetric = layer.bar;
      if (barMetric != null) {
        final limit = findLimit(barMetric);
        fraction = limit?.barFraction(barMetric.mode, now);
        final barStatus = channelStatus(limit, fraction != null);
        final value = fraction == null
            ? barMetric.mode == LayerMode.reset
                  ? '未知比例（缺少重置時間或窗口長度）'
                  : '無可用配額比例'
            : '${(fraction.clamp(0, 1) * 100).toStringAsFixed(1)}%'
                  ' · ${limit!.valueText(barMetric.mode, now, raw: prefs.rawValues)}';
        describe(row, '條狀', barMetric, limit, value, barStatus);
      }
      layers.add({
        'text': text,
        'showBar': barMetric != null,
        'fraction': fraction,
      });
    }
    if (account == null) {
      tooltip.add(source?.unavailable ?? '目前清單找不到這個帳號，pin 未自動改綁。');
    }
    if (known != null) {
      tooltip.add('來源更新：${ageText(known.fetchedAt, now)}');
      if (accountStale(known)) tooltip.add('舊資料 · 待來源更新');
    }
    if (known?.issue != null) tooltip.add(known!.issue!);
    if (known?.disabled == true && known?.issue == null) {
      tooltip.add('OMP 已停用此憑證；請到 OMP 處理登入。');
    }
    if (error != null) tooltip.add('查詢失敗，保留上次已知資料。');
    return {
      'id': pin.id,
      'provider': source?.provider ?? known?.provider ?? 'unknown',
      'title': title,
      'tooltip': tooltip.join('\n'),
      'showIcon': pin.showIcon,
      'label': pin.label,
      'labelWidth': pin.labelWidth,
      'barWidth': prefs.pinBarWidth,
      'color': pin.color,
      'layers': layers,
    };
  }

  Map<String, Object?> panelView() {
    final pinnedKeys = preferences.pins.map((pin) => pin.accountKey).toSet();
    final sourcePins = {
      for (final key in _sources.keys) ?_sourceAccount(key): key,
    };
    final refreshAt = nextRefresh;
    final String refreshStatus;
    if (loading) {
      refreshStatus = '向 OMP 查詢中…';
    } else if (refreshAt != null) {
      final remaining = refreshAt.difference(now);
      final countdown = remaining <= Duration.zero
          ? '即將更新'
          : remaining < const Duration(minutes: 1)
          ? '不到 1 分鐘後更新'
          : '${(remaining.inSeconds / 60).ceil()} 分鐘後更新';
      refreshStatus = '${error == null ? '下次更新' : '查詢失敗'} · $countdown';
    } else {
      refreshStatus = '等待來源資料';
    }
    return {
      'initialized': initialized,
      'loading': loading,
      'theme': preferences.theme.name,
      'layout': preferences.layout.name,
      'dense': preferences.dense,
      'footer': refreshStatus,
      'footerTooltip': [
        refreshStatus,
        if (snapshot != null) '快照 ${ageText(snapshot!.generatedAt, now)}',
        '每 ${preferences.refreshIntervalMinutes} 分鐘更新',
      ].join('\n'),
      'notices': [
        if (error != null)
          '$error${snapshot == null ? '' : '\n保留上次已知資料；來源更新時間未重設。'}',
        ?storageError,
      ],
      'emptyMessage': !initialized || loading && snapshot == null
          ? '正在讀取 OMP 的訂閱用量…'
          : snapshot == null
          ? '目前沒有可顯示的 OMP 用量。請先在 OMP 登入訂閱，或到設定確認 CLI 路徑。'
          : 'OMP 未回報可查詢的帳號；不代表所有登入的 provider 都沒有配額。',
      'accounts': [
        for (final account in orderedAccounts())
          _panelAccount(account, pinnedKeys, sourcePin: sourcePins[account]),
      ],
    };
  }

  String? _oauthReloginWarning(UsageAccount account) {
    final deadline = account.oauthReloginEstimatedAt;
    if (account.provider != 'anthropic' ||
        account.disabled ||
        deadline == null) {
      return null;
    }
    final remaining = deadline.difference(now);
    final message = remaining <= Duration.zero
        ? '請重新登入'
        : '${remaining < const Duration(minutes: 1) ? '' : '約'}'
              '${_countdownText(remaining)}內重新登入';
    return '⚠ OAuth · $message'
        '${_observationStale(account.oauthReminderFetchedAt) ? ' · 舊資料' : ''}';
  }

  Map<String, Object?> _resetSeatView(UsageAccount account) {
    final count = account.resetSeatCount!;
    final expiry = account.soonestResetSeatExpiresAt;
    final remaining = expiry?.difference(now);
    final status = remaining == null
        ? 'missing'
        : remaining <= Duration.zero
        ? 'expired'
        : remaining <= const Duration(days: 3)
        ? 'urgent'
        : remaining <= const Duration(days: 7)
        ? 'warning'
        : 'normal';
    final String countdown;
    if (status == 'expired') {
      countdown = '已到期 · 待來源更新';
    } else if (remaining != null && remaining > Duration.zero) {
      countdown = '${_countdownText(remaining)}後到期';
    } else {
      countdown = '到期時間未知';
    }
    final String detail;
    if (expiry == null) {
      detail = '最早到期 · 無資料';
    } else {
      final local = expiry.toLocal();
      final date =
          '${local.year}-${local.month.toString().padLeft(2, '0')}-'
          '${local.day.toString().padLeft(2, '0')} '
          '${local.hour.toString().padLeft(2, '0')}:'
          '${local.minute.toString().padLeft(2, '0')}';
      detail = '最早到期 · $date';
    }
    final stale =
        account.resetCreditsFetchedAt != null &&
        _observationStale(account.resetCreditsFetchedAt);
    return {
      'count': count.toString(),
      'status': status,
      'countdown': '$countdown${stale ? ' · 舊資料' : ''}',
      'detail': detail,
    };
  }

  Map<String, Object?> _panelAccount(
    UsageAccount account,
    Set<String> pinnedKeys, {
    required String? sourcePin,
  }) {
    final hidden =
        preferences.accountPreferences[account.key]?.hiddenLimitIds.toSet() ??
        const <String>{};
    final warnings = [
      ?_oauthReloginWarning(account),
      if (account.issue != null) account.issue!,
      if (account.disabled && account.issue == null) 'OMP 已停用此憑證；請到 OMP 處理登入。',
      if (!account.identityKnown && sourcePin == null) '來源缺少可靠帳號識別，無法釘選到選單列。',
    ];
    final supportsResetCredits =
        account.provider == 'openai-codex' || account.provider == 'anthropic';
    final limits = <Map<String, Object?>>[];
    var needsAttention =
        warnings.isNotEmpty || accountStale(account) || error != null;
    for (final limit in account.limits) {
      final value = limit.valueText(
        LayerMode.remaining,
        now,
        raw: preferences.rawValues,
      );
      final sourceStatus = limitStatus(account, limit);
      final status = sourceStatus == 'ok' && value == '無資料'
          ? 'missing'
          : sourceStatus;
      if (status != 'ok') needsAttention = true;
      if (hidden.contains(limit.id) && status == 'ok') continue;
      limits.add({
        'id': limit.id,
        'label': account.limitLabel(limit),
        'value': value,
        'reset': switch (limit.resetState(now)) {
          ResetState.unknown => '無重置時間',
          ResetState.notStarted =>
            '尚未開始計時 · ${limit.valueText(LayerMode.reset, now)}',
          ResetState.due => '重置期限已到 · 待來源更新',
          ResetState.upcoming => '${limit.valueText(LayerMode.reset, now)}後重置',
        },
        'fraction': limit.fraction(LayerMode.remaining),
        'status': status,
        'warning': limit.status != 'ok'
            ? '來源狀態：${limit.status}'
            : status == 'stale'
            ? '舊資料 · 待來源更新'
            : status == 'error'
            ? '查詢異常 · 保留已知資料'
            : status == 'missing'
            ? '缺少配額數值'
            : null,
      });
    }
    return {
      'id': account.key,
      'provider': account.provider,
      'name': providerName(account.provider),
      'label': accountLabel(account),
      'plan': account.plan,
      'organization': account.orgName,
      if (supportsResetCredits && (account.resetSeatCount ?? 0) > 0)
        'resetSeats': _resetSeatView(account),
      'age':
          '${accountStale(account) ? '舊資料 · ' : ''}${ageText(account.fetchedAt, now)}',
      'pinned':
          pinnedKeys.contains(account.key) ||
          sourcePin != null && pinnedKeys.contains(sourcePin),
      'warning': warnings.isEmpty ? null : warnings.join('\n'),
      'needsAttention': needsAttention || account.limits.isEmpty,
      'emptyMessage': account.limits.isEmpty
          ? '沒有可用的配額資料；不代表 0% 或無限制。'
          : '此帳號的一般窗口已在顯示設定隱藏。',
      'limits': limits,
    };
  }

  Future<void> _publishPanel() async {
    if (_disposed) return;
    try {
      await desktop.updatePanel(panelView());
    } on Object {
      error = 'macOS 用量面板更新失敗。請重新啟動 app。';
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _publishMenu() async {
    if (_disposed) return;
    try {
      await desktop.updatePins([
        for (final pin in preferences.pins) pinView(pin),
      ]);
    } on Object {
      error = 'macOS 選單列更新失敗。請重新啟動 app。';
      _changed();
    }
  }

  void _changed() {
    if (_disposed) return;
    notifyListeners();
    unawaited(_publishPanel());
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _adapter?.cancel();
    _pollTimer?.cancel();
    _clockTimer?.cancel();
    desktop.onEvent = null;
    super.dispose();
  }
}
