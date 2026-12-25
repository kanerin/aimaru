import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aimaru/features/budget/domain/budget_plan.dart';
import 'package:aimaru/models/models.dart';
import 'package:aimaru/screens/calendar_screen.dart';
import 'package:aimaru/services/couple_service.dart';
import 'package:aimaru/services/google_calendar_cache_service.dart';
import 'package:aimaru/services/google_calendar_service.dart';
import 'package:aimaru/services/settings_service.dart';

// カレンダー画面がストリームエラーで（無限ローディングではなく、予定が0件に
// 見える空のカレンダーで）固まらないことと、基本的な表示・遷移経路を確かめる。
// todos_screen_test.dart / trash_screen_test.dart と同じ再発防止パターン。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const coupleId = 'couple-1';
  const meUid = 'me';
  final today = DateTime(2026, 8, 20);

  late FakeFirebaseFirestore db;

  setUpAll(() async {
    await initializeDateFormatting('ja');
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = FakeFirebaseFirestore();
  });

  Widget wrap(
    Stream<Map<DateTime, List<AimaruEvent>>> stream, {
    SettingsService? settingsServiceOverride,
    NavigatorObserver? observer,
    GoogleCalendarService? googleCalendarServiceOverride,
    GoogleCalendarCacheService? googleCalendarCacheServiceOverride,
    Stream<BudgetPlan?>? activeBudgetPlanStream,
    DateTime Function()? clock,
  }) =>
      MaterialApp(
        navigatorObservers: observer != null ? [observer] : [],
        home: CalendarScreen(
          coupleId: coupleId,
          eventsStreamOverride: stream,
          // getMyCoupleがnullを返す（couplesドキュメントを何も作らない）限り
          // _loadMembersはFirestoreの生のusers参照へ進まず早期return するため、
          // Firebase未初期化のテストでも安全に動く。
          coupleServiceOverride: CoupleService(firestore: db, uid: meUid),
          settingsServiceOverride: settingsServiceOverride,
          googleCalendarServiceOverride: googleCalendarServiceOverride,
          googleCalendarCacheServiceOverride: googleCalendarCacheServiceOverride,
          currentUidOverride: meUid,
          nowOverride: clock ?? (() => today),
          activeBudgetPlanStreamOverride: activeBudgetPlanStream,
        ),
      );

  AimaruEvent buildEvent({
    required String title,
    DateTime? date,
    String createdBy = meUid,
    EventVisibility visibility = EventVisibility.shared,
  }) =>
      AimaruEvent(
        id: title,
        coupleId: coupleId,
        title: title,
        date: date ?? today,
        type: EventType.plan,
        createdBy: createdBy,
        visibility: visibility,
      );

  testWidgets('ストリームがエラーになったら無限ローディングではなくエラー表示にする', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.addError(Exception('PERMISSION_DENIED'));
    await tester.pump();

    expect(find.textContaining('読み込みに失敗'), findsOneWidget);

    await controller.close();
  });

  testWidgets('データが来たら全体表示のカレンダーに予定のタイトルが表示される', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add({today: [buildEvent(title: '水族館デート')]});
    await tester.pump();

    expect(find.textContaining('水族館デート'), findsOneWidget);
    expect(find.textContaining('読み込みに失敗'), findsNothing);

    await controller.close();
  });

  testWidgets('日付をタップすると選択表示に切り替わり予定一覧が出る', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add({today: [buildEvent(title: '水族館デート')]});
    await tester.pump();

    await tester.tap(find.text('${today.day}').first);
    await tester.pump();

    expect(find.textContaining('水族館デート'), findsOneWidget);
    expect(find.text('1件'), findsOneWidget);

    await controller.close();
  });

  testWidgets('privateな予定には鍵アイコンが付く', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add({
      today: [
        buildEvent(
          title: '自分だけの予定',
          createdBy: meUid,
          visibility: EventVisibility.private,
        ),
      ],
    });
    await tester.pump();

    await tester.tap(find.text('${today.day}').first);
    await tester.pump();

    expect(find.byIcon(Icons.lock_outline), findsOneWidget);

    await controller.close();
  });

  testWidgets('予定をタップすると詳細画面へ遷移する', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    final observer = _RecordingNavigatorObserver();
    await tester.pumpWidget(wrap(controller.stream, observer: observer));

    controller.add({today: [buildEvent(title: '水族館デート')]});
    await tester.pump();

    await tester.tap(find.text('${today.day}').first);
    await tester.pump();
    // EventDetailScreen自体はFirebase初期化なしにはビルドできないため、
    // ここではpushされたこと自体だけを見る（todos_screen_test.dartと同じ設計）。
    await tester.tap(find.textContaining('水族館デート'));

    expect(observer.pushedCount, greaterThanOrEqualTo(1));

    await controller.close();
  });

  testWidgets('選択日の予定カードはタップに反応する波紋（InkWell）を持つ', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add({today: [buildEvent(title: '水族館デート')]});
    await tester.pump();
    await tester.tap(find.text('${today.day}').first);
    await tester.pump();

    final card = find.ancestor(
      of: find.textContaining('水族館デート'),
      matching: find.byType(InkWell),
    );
    expect(card, findsOneWidget);
    expect(tester.widget<InkWell>(card).onTap, isNotNull);

    await controller.close();
  });

  testWidgets('FABをタップすると予定作成画面へ遷移する', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    final observer = _RecordingNavigatorObserver();
    await tester.pumpWidget(wrap(controller.stream, observer: observer));

    controller.add({});
    await tester.pump();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pump();

    expect(observer.pushedCount, 1);

    await controller.close();
  });

  testWidgets('メンバーの表示名を読み込んで予定のアバターに反映する', (tester) async {
    const partnerUid = 'partner';
    await db.collection('couples').doc(coupleId).set({
      'memberIds': [meUid, partnerUid],
      'inviteCode': 'ABCDEF',
      'createdAt': Timestamp.fromDate(today),
    });
    await db.collection('users').doc(partnerUid).set({'displayName': 'あいこ'});

    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(controller.stream));
    // _loadMembersはgetMyCouple → getMemberProfilesと非同期を挟むため、
    // 予定を流し込む前に一度落ち着かせておく。
    await tester.pumpAndSettle();

    controller.add({
      today: [buildEvent(title: '相手の予定', createdBy: partnerUid)],
    });
    await tester.pump();

    await tester.tap(find.text('${today.day}').first);
    await tester.pump();

    expect(find.text('あ'), findsOneWidget);

    await controller.close();
  });

  testWidgets('パートナーの共有Googleカレンダー予定が📅アイコン付きで表示される', (tester) async {
    SharedPreferences.setMockInitialValues({'show_google_calendar': true});
    const partnerUid = 'partner';
    await db
        .collection('couples')
        .doc(coupleId)
        .collection('googleCalendarCache')
        .doc(partnerUid)
        .set({
      'events': [
        GCalEventSummary(
          id: 'g1',
          title: 'ジムに行く',
          start: today,
          end: today.add(const Duration(hours: 1)),
          allDay: false,
        ).toMap(),
      ],
      'updatedAt': Timestamp.fromDate(today),
    });

    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(
      controller.stream,
      googleCalendarServiceOverride: _FakeGoogleCalendarService(),
      googleCalendarCacheServiceOverride: GoogleCalendarCacheService(firestore: db, uid: meUid),
    ));
    await tester.pumpAndSettle();

    controller.add({});
    await tester.pump();

    expect(find.textContaining('ジムに行く'), findsOneWidget);
    expect(find.textContaining('📅'), findsWidgets);

    await controller.close();
  });

  testWidgets('パートナーがprivate指定したGoogle予定は表示されない', (tester) async {
    SharedPreferences.setMockInitialValues({'show_google_calendar': true});
    const partnerUid = 'partner';
    await db
        .collection('couples')
        .doc(coupleId)
        .collection('googleCalendarCache')
        .doc(partnerUid)
        .set({
      'events': [
        GCalEventSummary(
          id: 'g2',
          title: '内緒の予定',
          start: today,
          end: today.add(const Duration(hours: 1)),
          allDay: false,
          visibility: EventVisibility.private,
        ).toMap(),
      ],
      'updatedAt': Timestamp.fromDate(today),
    });

    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(
      controller.stream,
      googleCalendarServiceOverride: _FakeGoogleCalendarService(),
      googleCalendarCacheServiceOverride: GoogleCalendarCacheService(firestore: db, uid: meUid),
    ));
    await tester.pumpAndSettle();

    controller.add({});
    await tester.pump();

    expect(find.textContaining('内緒の予定'), findsNothing);

    await controller.close();
  });

  testWidgets('Googleカレンダーの同期に失敗しても例外を漏らさず、予定は表示し続ける', (tester) async {
    SharedPreferences.setMockInitialValues({'show_google_calendar': true});
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(
      controller.stream,
      googleCalendarServiceOverride: _ThrowingGoogleCalendarService(),
      googleCalendarCacheServiceOverride: GoogleCalendarCacheService(firestore: db, uid: meUid),
    ));
    await tester.pumpAndSettle();

    controller.add({today: [buildEvent(title: '水族館デート')]});
    await tester.pump();
    await tester.tap(find.text('${today.day}').first);
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('水族館デート'), findsOneWidget);

    await controller.close();
  });

  testWidgets('表示設定の読み込みに失敗しても例外を漏らさず、予定は表示し続ける', (tester) async {
    final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    await tester.pumpWidget(wrap(
      controller.stream,
      settingsServiceOverride: _ThrowingSettingsService(),
    ));
    await tester.pumpAndSettle();

    controller.add({today: [buildEvent(title: '水族館デート')]});
    await tester.pump();
    await tester.tap(find.text('${today.day}').first);
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('水族館デート'), findsOneWidget);

    await controller.close();
  });

  group('Googleカレンダーの再取得', () {
    late _CountingGoogleCalendarService google;
    late DateTime now;
    late StreamController<Map<DateTime, List<AimaruEvent>>> controller;

    setUp(() {
      SharedPreferences.setMockInitialValues({'show_google_calendar': true});
      google = _CountingGoogleCalendarService();
      now = today;
      controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
    });

    GCalEventSummary googleEvent(String title) => GCalEventSummary(
          id: title,
          title: title,
          start: today,
          end: today.add(const Duration(hours: 1)),
          allDay: false,
        );

    Future<void> open(WidgetTester tester) async {
      await tester.pumpWidget(wrap(
        controller.stream,
        clock: () => now,
        googleCalendarServiceOverride: google,
        googleCalendarCacheServiceOverride: GoogleCalendarCacheService(firestore: db, uid: meUid),
      ));
      controller.add({});
      await tester.pumpAndSettle();
    }

    Future<void> resume(WidgetTester tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    }

    testWidgets('アプリに戻ると同じ月でも取り直し、Google側で足した予定が出る', (tester) async {
      await open(tester);
      expect(google.calls, 1);

      google.events = [googleEvent('歯医者')];
      now = now.add(const Duration(minutes: 2));
      await resume(tester);

      expect(google.calls, 2);
      expect(find.textContaining('歯医者'), findsOneWidget);
      await controller.close();
    });

    testWidgets('直前に同期したばかりなら復帰しても取り直さない', (tester) async {
      await open(tester);
      now = now.add(const Duration(seconds: 30));
      await resume(tester);

      expect(google.calls, 1);
      await controller.close();
    });

    testWidgets('表示設定がオフに変わっていたら復帰しても書き戻さない', (tester) async {
      await open(tester);
      SharedPreferences.setMockInitialValues({'show_google_calendar': false});
      now = now.add(const Duration(minutes: 2));
      await resume(tester);

      expect(google.calls, 1);
      await controller.close();
    });

    testWidgets('更新ボタンは間隔に関係なく取り直し、完了を知らせる', (tester) async {
      await open(tester);
      google.events = [googleEvent('歯医者')];
      await tester.tap(find.byIcon(Icons.sync));
      await tester.pumpAndSettle();

      expect(google.calls, 2);
      expect(find.textContaining('歯医者'), findsOneWidget);
      expect(find.text('Googleカレンダーの予定を更新しました'), findsOneWidget);
      await controller.close();
    });

    testWidgets('更新に失敗しても表示中のGoogle予定は消えず、理由を知らせる', (tester) async {
      google.events = [googleEvent('歯医者')];
      await open(tester);
      expect(find.textContaining('歯医者'), findsOneWidget);

      google.error = const GCalFetchException('通信環境を確認してください');
      await tester.tap(find.byIcon(Icons.sync));
      await tester.pumpAndSettle();

      expect(find.textContaining('歯医者'), findsOneWidget);
      expect(find.textContaining('通信環境を確認してください'), findsOneWidget);
      await controller.close();
    });

    testWidgets('Googleカレンダー表示がオフなら更新ボタンを出さない', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await open(tester);

      expect(find.byIcon(Icons.sync), findsNothing);
      expect(google.calls, 0);
      await controller.close();
    });
  });

  group('家計の確定プランのボーナス表示', () {
    // 今日（8/20）支給のボーナスを持つ確定プラン
    BudgetPlan planWithBonusToday() => BudgetPlan(
          name: '確定プラン',
          isActive: true,
          members: const [
            BudgetMember(memberId: meUid, displayName: 'あい', monthlyTakeHome: 200000),
            BudgetMember(
              memberId: 'partner',
              displayName: 'まる',
              monthlyTakeHome: 300000,
              bonuses: [Bonus(month: 8, amount: 400000, payDay: 20)],
            ),
          ],
          savingsGoal: SavingsGoal(
            targetAmount: 0,
            startDate: DateTime(2026, 1, 1),
            deadline: DateTime(2027, 12, 31),
          ),
        );

    testWidgets('設定でオンにすると、支給日にボーナスを表示する', (tester) async {
      SharedPreferences.setMockInitialValues({'show_budget_bonuses': true});
      final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
      final budget = StreamController<BudgetPlan?>();
      await tester.pumpWidget(wrap(controller.stream, activeBudgetPlanStream: budget.stream));
      controller.add({});
      await tester.pumpAndSettle();

      budget.add(planWithBonusToday());
      // 1回目のpumpでプランが届き（setState）、2回目で描画に反映される
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('まるのボーナス'), findsOneWidget);

      // 選択表示では金額も出す
      await tester.tap(find.text('${today.day}').first);
      await tester.pump();
      expect(find.text('1件'), findsOneWidget);
      expect(find.textContaining('400,000円'), findsOneWidget);

      await controller.close();
      await budget.close();
    });

    testWidgets('設定がオフ（既定）なら確定プランを購読せず、ボーナスも出さない', (tester) async {
      final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
      final budget = StreamController<BudgetPlan?>();
      await tester.pumpWidget(wrap(controller.stream, activeBudgetPlanStream: budget.stream));
      controller.add({});
      await tester.pumpAndSettle();

      expect(budget.hasListener, isFalse);
      expect(find.textContaining('ボーナス'), findsNothing);

      await controller.close();
      // 一度も購読されていないStreamControllerのclose()は完了しないのでawaitしない
      unawaited(budget.close());
    });

    testWidgets('確定プランの読み込みに失敗してもカレンダーは壊れず、予定は表示し続ける', (tester) async {
      SharedPreferences.setMockInitialValues({'show_budget_bonuses': true});
      final controller = StreamController<Map<DateTime, List<AimaruEvent>>>();
      final budget = StreamController<BudgetPlan?>();
      await tester.pumpWidget(wrap(controller.stream, activeBudgetPlanStream: budget.stream));
      controller.add({today: [buildEvent(title: '水族館デート')]});
      await tester.pumpAndSettle();

      budget.addError(Exception('PERMISSION_DENIED'));
      await tester.pump();
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.textContaining('水族館デート'), findsOneWidget);
      expect(find.textContaining('ボーナス'), findsNothing);

      await controller.close();
      await budget.close();
    });
  });
}

// GoogleCalendarService本体はGoogleSignInの実プラグインを叩くため、
// テストからはfetchEventsだけ差し替えて実際のGoogle通信を避ける。
class _FakeGoogleCalendarService extends GoogleCalendarService {
  @override
  Future<List<GCalEventSummary>> fetchEvents({
    required DateTime start,
    required DateTime end,
  }) async =>
      [];
}

class _CountingGoogleCalendarService extends GoogleCalendarService {
  int calls = 0;
  List<GCalEventSummary> events = [];
  Exception? error;

  @override
  Future<List<GCalEventSummary>> fetchEvents({
    required DateTime start,
    required DateTime end,
  }) async {
    calls++;
    final e = error;
    if (e != null) throw e;
    return events;
  }
}

class _ThrowingGoogleCalendarService extends GoogleCalendarService {
  @override
  Future<List<GCalEventSummary>> fetchEvents({
    required DateTime start,
    required DateTime end,
  }) async =>
      throw Exception('google sign-in failed');
}

class _ThrowingSettingsService extends SettingsService {
  @override
  Future<bool> getShowGoogleCalendar() async => throw Exception('prefs failed');

  @override
  Future<bool> getShowHolidays() async => throw Exception('prefs failed');

  @override
  Future<bool> getWeekStartsMonday() async => throw Exception('prefs failed');

  @override
  Future<bool> getShowBudgetBonuses() async => throw Exception('prefs failed');
}

class _RecordingNavigatorObserver extends NavigatorObserver {
  int pushedCount = 0;

  @override
  void didPush(Route route, Route? previousRoute) {
    // 最初のpushはCalendarScreen自体のホームルートなので数えない。
    if (previousRoute != null) pushedCount++;
  }
}
