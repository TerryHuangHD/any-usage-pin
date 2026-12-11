import 'dart:io';

import 'package:any_usage_pin/controller.dart';
import 'package:any_usage_pin/core.dart';
import 'package:any_usage_pin/ui/customize.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final observed = DateTime.utc(2026, 10, 4, 8);
  late UsageController controller;

  setUp(() {
    controller = UsageController()..now = observed;
  });
  tearDown(() => controller.dispose());

  Map<String, Object?> project(
    List<UsageLimit> limits, {
    AccountPreference? preference,
  }) {
    controller.preferences = Preferences(
      layout: PanelLayout.focus,
      accountPreferences: {
        'member':
            preference ??
            AccountPreference(
              hiddenLimitIds: limits.map((limit) => limit.id).toList(),
            ),
      },
    );
    controller.snapshot = UsageSnapshot(
      generatedAt: observed,
      coverageNote: '',
      accounts: [
        UsageAccount(
          key: 'member',
          provider: 'anthropic',
          displayName: 'Claude',
          identityKnown: true,
          fetchedAt: observed,
          limits: limits,
        ),
      ],
    );
    return (controller.panelView()['accounts'] as List).single
        as Map<String, Object?>;
  }

  Map<String, Object?>? resetSeats({
    int? count = 3,
    DateTime? expiry,
    DateTime? fetchedAt,
    String provider = 'anthropic',
  }) {
    controller.snapshot = UsageSnapshot(
      generatedAt: observed,
      coverageNote: '',
      accounts: [
        UsageAccount(
          key: 'member',
          provider: provider,
          displayName: 'Member',
          identityKnown: true,
          fetchedAt: observed,
          resetSeatCount: count,
          soonestResetSeatExpiresAt: expiry,
          resetCreditsFetchedAt: fetchedAt ?? observed,
          limits: const [],
        ),
      ],
    );
    return (controller.panelView()['accounts'] as List).single['resetSeats']
        as Map<String, Object?>?;
  }

  test(
    'OMP countdown changes from unstarted to running without refilling quota',
    () {
      UsageSnapshot snapshot(DateTime? reset) => UsageSnapshot.fromOmpJson({
        'generatedAt': observed.millisecondsSinceEpoch,
        'reports': [
          {
            'provider': 'anthropic',
            'fetchedAt': observed.millisecondsSinceEpoch,
            'metadata': {'email': 'member@example.invalid'},
            'status': 'ok',
            'limits': [
              {
                'id': 'session',
                'label': 'Five hour',
                'status': 'ok',
                'window': {
                  'durationMs': const Duration(hours: 5).inMilliseconds,
                  'resetsAt': ?reset?.millisecondsSinceEpoch,
                },
                'amount': {'unit': 'percent', 'remaining': 75},
              },
            ],
          },
        ],
      });
      controller.snapshot = snapshot(null);
      final pin = PinPreference(
        id: 'session-pin',
        accountKey: controller.snapshot!.accounts.single.key,
        top: const PinLayer(
          text: PinMetric(limitId: 'session', mode: LayerMode.reset),
          bar: PinMetric(limitId: 'session', mode: LayerMode.reset),
        ),
      );
      Map<String, Object?> row() =>
          (controller.pinView(pin)['layers'] as List).single
              as Map<String, Object?>;
      expect(row()['fraction'], 1);

      controller.now = observed.add(const Duration(seconds: 30));
      expect(row()['fraction'], 1);

      controller.now = observed;
      controller.snapshot = snapshot(observed.add(const Duration(hours: 2)));
      expect(row()['fraction'], .4);

      controller.now = observed.add(const Duration(hours: 2));
      expect(row()['text'], '待更新');
      expect(row()['fraction'], 0);
      expect(
        controller.snapshot!.accounts.single.limits.single.fraction(
          LayerMode.remaining,
        ),
        .75,
      );
    },
  );

  test('pin reset precision follows actual day and minute boundaries', () {
    final pin = PinPreference(
      id: 'reset-pin',
      accountKey: 'member',
      top: const PinLayer(
        text: PinMetric(limitId: 'weekly', mode: LayerMode.reset),
        bar: PinMetric(limitId: 'weekly', mode: LayerMode.reset),
      ),
    );
    void snapshot(UsageLimit limit) {
      controller.snapshot = UsageSnapshot(
        generatedAt: observed,
        coverageNote: '',
        accounts: [
          UsageAccount(
            key: 'member',
            provider: 'anthropic',
            displayName: 'Claude',
            identityKnown: true,
            fetchedAt: observed,
            limits: [limit],
          ),
        ],
      );
    }

    for (final (remaining, text) in [
      (const Duration(days: 6, hours: 14), '6d'),
      (const Duration(hours: 24), '1d'),
      (const Duration(hours: 23, minutes: 59, seconds: 59), '23:59'),
      (const Duration(hours: 1, minutes: 44, seconds: 59), '1:44'),
      (const Duration(minutes: 1, seconds: 59), '0:01'),
      (const Duration(microseconds: 1), '0:00'),
      (Duration.zero, '待更新'),
    ]) {
      snapshot(
        UsageLimit(
          id: 'weekly',
          label: 'Weekly',
          status: 'ok',
          duration: const Duration(days: 7),
          resetsAt: observed.add(remaining),
        ),
      );
      final row = (controller.pinView(pin)['layers'] as List).single as Map;
      expect(row['text'], text, reason: '$remaining');
      if (remaining == const Duration(days: 6, hours: 14)) {
        expect(row['fraction'], closeTo(158 / 168, 1e-12));
      }
    }

    snapshot(
      const UsageLimit(
        id: 'weekly',
        label: 'Weekly',
        status: 'ok',
        duration: Duration(hours: 5),
        resetNotStarted: true,
      ),
    );
    final unstarted = (controller.pinView(pin)['layers'] as List).single as Map;
    expect(unstarted['text'], '5:00');
    expect(unstarted['fraction'], 1);
    snapshot(const UsageLimit(id: 'weekly', label: 'Weekly', status: 'ok'));
    final missing = (controller.pinView(pin)['layers'] as List).single as Map;
    expect(missing['text'], '無重置時間');
    expect(missing['fraction'], isNull);
  });

  UsageSnapshot openCodeGoUsage(List<double> remaining) =>
      UsageSnapshot.fromOmpJson({
        'generatedAt': observed.millisecondsSinceEpoch,
        'reports': [
          for (final fraction in remaining)
            {
              'provider': 'opencode-go',
              'fetchedAt': observed.millisecondsSinceEpoch,
              'metadata': {'planType': 'OpenCode Go'},
              'limits': [
                for (final (id, label) in [
                  ('rolling-5h', '5 Hour limit'),
                  ('weekly', 'Weekly limit'),
                  ('monthly', 'Monthly limit'),
                ])
                  {
                    'id': id,
                    'label': label,
                    'status': 'ok',
                    'amount': {
                      'unit': 'percent',
                      'remainingFraction': fraction,
                    },
                  },
              ],
            },
        ],
      });

  test('OpenCode Go source usage shows no identity warning', () {
    final snapshot = openCodeGoUsage([1]);
    final legacy = snapshot.toJson();
    (legacy['accounts'] as List).single['issue'] = '用量無法可靠歸屬帳號，不能永久釘選。';

    Map<String, Object?> account() =>
        (controller.panelView()['accounts'] as List).single
            as Map<String, Object?>;

    for (final report in [snapshot, UsageSnapshot.fromJson(legacy)]) {
      controller.snapshot = report;
      final card = account();
      expect(card['label'], isEmpty);
      expect(card['warning'], isNull);
      expect(card['needsAttention'], isFalse);
      final limits = card['limits'] as List;
      expect(limits, hasLength(3));
      expect(
        limits.map(
          (limit) => (limit['value'], limit['status'], limit['warning']),
        ),
        everyElement(('100%', 'ok', null)),
      );
    }

    controller.error = 'OMP 用量查詢失敗';
    expect(
      (account()['limits'] as List).map((limit) => limit['warning']),
      everyElement('查詢異常 · 保留已知資料'),
    );
  });

  testWidgets('OpenCode Go can be selected when adding a menu bar pin', (
    tester,
  ) async {
    controller.snapshot = openCodeGoUsage([1]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomizePage(controller: controller, onClose: () {}),
        ),
      ),
    );

    await tester.tap(find.text('新增 pin'));
    await tester.pumpAndSettle();
    expect(find.text('OpenCode Go · 來源用量'), findsOneWidget);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    expect(find.text('OpenCode Go · 來源用量'), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
  });

  testWidgets('account settings omit an unbound account label', (tester) async {
    controller.snapshot = openCodeGoUsage([1]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomizePage(controller: controller, onClose: () {}),
        ),
      ),
    );

    final edit = find.byTooltip('帳號顯示設定');
    await tester.scrollUntilVisible(
      edit,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('OpenCode Go'), findsOneWidget);
    expect(find.text('無法辨識的帳號'), findsNothing);

    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(find.text('帳號與別名'), findsOneWidget);
    expect(find.byType(SelectableText), findsNothing);
  });

  testWidgets('account windows keep their saved order until dragged', (
    tester,
  ) async {
    final account = UsageAccount(
      key: 'member',
      provider: 'anthropic',
      displayName: 'Claude',
      limits: const [
        UsageLimit(id: 'session', label: 'Session'),
        UsageLimit(id: 'weekly', label: 'Weekly'),
        UsageLimit(id: 'opus', label: 'Opus'),
      ],
    );
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return const SizedBox();
          },
        ),
      ),
    );
    Future<AccountPreference?> edit(Future<void> Function() change) async {
      final result = showDialog<AccountPreference>(
        context: context,
        builder: (_) => AccountEditor(
          account: account,
          current: AccountPreference(limitOrder: ['weekly', 'retired']),
          title: '',
        ),
      );
      await tester.pumpAndSettle();
      await change();
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      return result;
    }

    final untouched = await edit(() async {});
    expect(untouched!.limitOrder, ['weekly', 'retired']);

    final dragged = await edit(() async {
      final handles = find.byIcon(Icons.drag_indicator);
      final drag = await tester.startGesture(tester.getCenter(handles.last));
      await drag.moveTo(tester.getCenter(handles.first));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
    });
    expect(dragged!.limitOrder, ['opus', 'weekly', 'session']);
  });

  test('a saved OpenCode Go pin follows only a unique usage report', () async {
    final directory = await Directory.systemTemp.createTemp('usage-pin-');
    addTearDown(() => directory.delete(recursive: true));
    controller.snapshot = openCodeGoUsage([.75]);
    final target = controller.pinTargets(controller.orderedAccounts()).single;
    await AppStorage(directory: directory).savePreferences(
      Preferences(
        pins: [
          PinPreference(
            id: 'go',
            accountKey: target.key,
            top: const PinLayer(
              text: PinMetric(limitId: 'rolling-5h', mode: LayerMode.remaining),
            ),
          ),
        ],
      ),
    );
    controller.preferences = await AppStorage(
      directory: directory,
    ).loadPreferences();
    final pin = controller.preferences.pins.single;
    Object? displayedQuota() =>
        (controller.pinView(pin)['layers'] as List).single['text'];
    List cards() => controller.panelView()['accounts'] as List;

    expect(displayedQuota(), '75%');
    expect(cards().single['pinned'], isTrue);
    expect(cards().single['warning'], isNull);

    for (final fractions in <List<double>>[
      [.10, .90],
      [],
    ]) {
      controller.snapshot = openCodeGoUsage(fractions);
      expect(controller.pinTargets(controller.orderedAccounts()), isEmpty);
      expect(displayedQuota(), '無資料');
      expect(controller.pinView(pin)['tooltip'], contains('已保留來源 pin'));
      expect(cards().any((card) => card['pinned'] == true), isFalse);
    }

    controller.snapshot = openCodeGoUsage([.55]);
    expect(displayedQuota(), '55%');
    expect(cards().single['pinned'], isTrue);
  });

  test('agy usage pins as an Antigravity source through query failures', () {
    UsageSnapshot usage({String? issue, bool reported = true}) => UsageSnapshot(
      generatedAt: observed,
      coverageNote: '',
      accounts: [
        UsageAccount(
          key: 'member',
          provider: 'anthropic',
          displayName: 'Claude',
          email: 'member@example.invalid',
          identityKnown: true,
          fetchedAt: observed,
        ),
        if (reported)
          UsageAccount(
            key: agySourceKey,
            provider: 'google-antigravity',
            displayName: 'google-antigravity',
            fetchedAt: issue == null ? observed : null,
            issue: issue,
            limits: [
              if (issue == null)
                UsageLimit(
                  id: 'gemini-weekly',
                  label: 'Gemini Models',
                  windowId: 'weekly',
                  unit: 'percent',
                  status: 'ok',
                  fetchedAt: observed,
                  remainingFraction: .71,
                ),
            ],
          ),
      ],
    );
    const pin = PinPreference(
      id: 'agy',
      accountKey: agySourceKey,
      top: PinLayer(
        text: PinMetric(limitId: 'gemini-weekly', mode: LayerMode.remaining),
      ),
    );
    controller.preferences = Preferences(pins: [pin]);
    Map<String, Object?> card() =>
        (controller.panelView()['accounts'] as List).last
            as Map<String, Object?>;
    Object? quota() =>
        (controller.pinView(pin)['layers'] as List).single['text'];
    String tooltip() => controller.pinView(pin)['tooltip'] as String;

    controller.snapshot = usage();
    final targets = Map.fromEntries(
      controller.pinTargets(controller.orderedAccounts()),
    );
    expect(targets.keys, ['member', agySourceKey]);
    expect(
      controller.pinTargetLabel(agySourceKey, targets[agySourceKey]),
      'Antigravity · 來源用量',
    );
    expect(quota(), '71%');
    expect(controller.pinView(pin)['provider'], 'google-antigravity');
    expect(card()['pinned'], isTrue);
    expect(card()['warning'], isNull);
    expect((card()['limits'] as List).single['label'], 'week · Gemini Models');

    // A failed agy query keeps the binding and explains the missing value.
    const failure = 'agy 用量查詢失敗，請在 agy 檢查登入與網路狀態。';
    controller.snapshot = usage(issue: failure);
    expect(quota(), '無資料');
    expect(tooltip(), contains(failure));
    expect(card()['pinned'], isTrue);
    expect(card()['warning'], failure);

    controller.snapshot = usage(reported: false);
    expect(
      controller.pinTargets(controller.orderedAccounts()).map((t) => t.key),
      ['member'],
    );
    expect(quota(), '無資料');
    expect(tooltip(), contains('目前沒有 agy 回報的 Antigravity 用量'));
    expect(
      controller.pinTargetLabel(agySourceKey, null),
      'Antigravity · 來源用量（目前不可用）',
    );
  });

  test('hidden meters reappear at reset deadline without refilling quota', () {
    final account = project([
      UsageLimit(
        id: 'healthy',
        label: 'Weekly',
        status: 'ok',
        unit: 'percent',
        remaining: 80,
        resetsAt: observed.add(const Duration(days: 1)),
      ),
      UsageLimit(
        id: 'due',
        label: 'Session',
        status: 'ok',
        unit: 'percent',
        remaining: 12,
        resetsAt: observed,
      ),
    ]);
    final limits = account['limits'] as List;
    expect(limits.map((limit) => limit['id']), ['due']);
    expect(limits.single['status'], 'stale');
    expect(limits.single['fraction'], .12);
    expect(account['needsAttention'], isTrue);
    expect(account['pinned'], isFalse);
  });

  test(
    'hidden missing and errored meters cannot disappear from focus warnings',
    () {
      final account = project([
        UsageLimit(
          id: 'missing',
          label: 'Session',
          status: 'ok',
          resetsAt: observed.add(const Duration(hours: 1)),
        ),
        const UsageLimit(id: 'failed', label: 'Weekly', status: 'error'),
      ]);
      final limits = account['limits'] as List;
      expect(limits.map((limit) => limit['id']), ['missing', 'failed']);
      expect(limits.map((limit) => limit['status']), ['missing', 'error']);
      expect(limits.first['fraction'], isNull);
      expect(account['needsAttention'], isTrue);
    },
  );

  test('panel windows follow the saved order, then the source order', () {
    final account = project(
      [
        for (final id in ['session', 'extra', 'weekly', 'opus'])
          UsageLimit(id: id, label: id),
      ],
      preference: AccountPreference(
        limitOrder: ['weekly', 'retired', 'session'],
      ),
    );
    expect((account['limits'] as List).map((limit) => limit['id']), [
      'weekly',
      'session',
      'extra',
      'opus',
    ]);
  });

  test('meter observation age overrides a fresh account observation', () {
    final account = project([
      UsageLimit(
        id: 'old',
        label: 'Session',
        status: 'ok',
        unit: 'percent',
        remaining: 30,
        fetchedAt: observed.subtract(const Duration(minutes: 10)),
      ),
      const UsageLimit(
        id: 'fresh',
        label: 'Weekly',
        status: 'ok',
        unit: 'percent',
        remaining: 90,
      ),
    ]);
    final limits = account['limits'] as List;
    expect(limits.map((limit) => limit['id']), ['old']);
    expect(limits.single['status'], 'stale');
    expect(account['needsAttention'], isTrue);
  });

  test('reset seat urgency advances at seven days, three days and expiry', () {
    final expiry = observed.add(const Duration(days: 8));
    for (final (remaining, status) in [
      (const Duration(days: 7, microseconds: 1), 'normal'),
      (const Duration(days: 7), 'warning'),
      (const Duration(days: 3, microseconds: 1), 'warning'),
      (const Duration(days: 3), 'urgent'),
      (const Duration(microseconds: 1), 'urgent'),
      (Duration.zero, 'expired'),
      (const Duration(minutes: -1), 'expired'),
    ]) {
      controller.now = expiry.subtract(remaining);
      final seats = resetSeats(expiry: expiry)!;
      expect(seats['status'], status, reason: '$remaining');
      expect(seats['count'], '3');
      expect(controller.snapshot!.accounts.single.resetSeatCount, 3);
      expect(
        (seats['countdown'] as String).contains('待來源更新'),
        status == 'expired',
      );
    }
  });

  test('reset seat countdown stays positive immediately before expiry', () {
    for (final (remaining, countdown) in [
      (const Duration(days: 2, hours: 3), '2天3時後到期'),
      (const Duration(hours: 2, minutes: 7), '2時7分後到期'),
      (const Duration(minutes: 1), '1分後到期'),
      (const Duration(seconds: 59), '不到 1 分鐘後到期'),
      (const Duration(microseconds: 1), '不到 1 分鐘後到期'),
    ]) {
      final seats = resetSeats(expiry: observed.add(remaining))!;
      expect(seats['countdown'], countdown);
    }
  });

  test('available reset seats retain their count when expiry is unknown', () {
    final undated = resetSeats()!;
    expect(undated['status'], 'missing');
    expect(undated['count'], '3');
    expect(undated['countdown'], '到期時間未知');
  });

  test(
    'missing and zero reset seat counts hide the block for Claude and Codex',
    () {
      for (final provider in ['anthropic', 'openai-codex']) {
        for (final count in [null, 0]) {
          expect(resetSeats(provider: provider, count: count), isNull);
          expect(
            resetSeats(
              provider: provider,
              count: count,
              expiry: observed.add(const Duration(hours: 1)),
            ),
            isNull,
          );
        }
      }
    },
  );

  test('stale reset credits retain expiry urgency and source seat count', () {
    final seats = resetSeats(
      provider: 'openai-codex',
      expiry: observed.add(const Duration(hours: 3)),
      fetchedAt: observed.subtract(const Duration(days: 1)),
    )!;
    expect(seats['status'], 'urgent');
    expect(seats['count'], '3');
    expect(seats['countdown'], '3時後到期 · 舊資料');
  });

  test(
    'OAuth reminders stay separate from healthy quota status and count down',
    () {
      final deadline = observed.add(const Duration(days: 6, hours: 8));
      controller.snapshot = UsageSnapshot(
        generatedAt: observed,
        coverageNote: '',
        accounts: [
          UsageAccount(
            key: 'member',
            provider: 'anthropic',
            displayName: 'Claude',
            identityKnown: true,
            fetchedAt: observed,
            oauthReloginEstimatedAt: deadline,
            oauthReminderFetchedAt: observed,
            limits: [
              UsageLimit(
                id: 'session',
                label: 'Session',
                status: 'ok',
                unit: 'percent',
                remaining: 75,
                resetsAt: observed.add(const Duration(hours: 2)),
              ),
            ],
          ),
        ],
      );
      Map<String, Object?> account() =>
          (controller.panelView()['accounts'] as List).single
              as Map<String, Object?>;
      expect(account()['warning'], '⚠ OAuth · 約6天8時內重新登入');
      expect(account()['needsAttention'], isTrue);
      expect((account()['limits'] as List).single['status'], 'ok');
      expect((account()['limits'] as List).single['fraction'], .75);

      controller.now = observed.add(const Duration(hours: 1));
      expect(account()['warning'], '⚠ OAuth · 約6天7時內重新登入 · 舊資料');
      controller.now = deadline;
      expect(account()['warning'], '⚠ OAuth · 請重新登入 · 舊資料');
    },
  );

  test('a renewed OAuth grant removes the reminder from the panel', () {
    Map<String, Object?> account(String text) {
      controller.snapshot = UsageSnapshot.fromOmpJson({
        'generatedAt': observed.millisecondsSinceEpoch,
        'reports': [
          {
            'provider': 'anthropic',
            'fetchedAt': observed.millisecondsSinceEpoch,
            'metadata': {'email': 'member@example.invalid'},
            'limits': [
              {
                'id': 'session',
                'status': 'ok',
                'amount': {'unit': 'percent', 'remaining': 75},
                'window': {
                  'resetsAt': observed
                      .add(const Duration(hours: 2))
                      .millisecondsSinceEpoch,
                },
              },
            ],
          },
        ],
      }, anthropicUsageText: text);
      return (controller.panelView()['accounts'] as List).single
          as Map<String, Object?>;
    }

    final warned = account(
      '  ⚠ member@example.invalid — re-login within 6d8h '
      '(Anthropic expires OAuth grants ~30d after login)',
    );
    expect(warned['needsAttention'], isTrue);
    final renewed = account('');
    expect(renewed['warning'], isNull);
    expect(renewed['needsAttention'], isFalse);
  });
}
