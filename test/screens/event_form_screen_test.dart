import 'dart:io';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aimaru/models/models.dart';
import 'package:aimaru/screens/event_form_screen.dart';
import 'package:aimaru/services/event_service.dart';
import 'package:aimaru/services/google_calendar_service.dart';
import 'package:aimaru/services/settings_service.dart';
import 'package:aimaru/services/storage_service.dart';
import 'package:aimaru/widgets/image_load_error.dart';

// StorageService/GoogleCalendarServiceは本番実装がFirebase/Google APIに
// 触れるため、必要なメソッドだけを差し替えたフェイクをサブクラスとして用意する
// （bug_report_screen_test.dartの_FakeStorageServiceと同じ設計）。
class _FakeStorageService extends StorageService {
  final Future<String> Function(String coupleId, String eventId, File file) uploadEventImageImpl;
  _FakeStorageService(this.uploadEventImageImpl);

  @override
  Future<String> uploadEventImage(String coupleId, String eventId, File file) =>
      uploadEventImageImpl(coupleId, eventId, file);
}

class _FakeGoogleCalendarService extends GoogleCalendarService {
  final Future<String?> Function(AimaruEvent event)? pushEventImpl;
  _FakeGoogleCalendarService({this.pushEventImpl});

  @override
  Future<String?> pushEvent(AimaruEvent event) =>
      pushEventImpl?.call(event) ?? Future.value(null);

  @override
  Future<GCalResult> deleteEvent(String googleEventId) => Future.value(const GCalResult.success());
}

// addEvent/updateEventの失敗経路（保存失敗時の画面挙動）を検証するための、
// 常に例外を投げるフェイク。
class _ThrowingEventService extends EventService {
  _ThrowingEventService({required FirebaseFirestore firestore, required String uid})
      : super(firestore: firestore, uid: uid);

  @override
  Future<AimaruEvent> addEvent(String coupleId, AimaruEvent event) async {
    throw Exception('firestore unavailable');
  }

  @override
  Future<void> updateEvent(AimaruEvent event) async {
    throw Exception('firestore unavailable');
  }
}

class _ThrowingSettingsService extends SettingsService {
  @override
  Future<bool> getDefaultSyncGoogleCalendar() async => throw Exception('prefs unavailable');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const coupleId = 'couple-1';
  const meUid = 'user-me';

  late FakeFirebaseFirestore db;
  late EventService eventService;

  setUpAll(() async {
    await initializeDateFormatting('ja');
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = FakeFirebaseFirestore();
    eventService = EventService(firestore: db, uid: meUid);
  });

  CollectionReference<Map<String, dynamic>> eventsRef() =>
      db.collection('couples').doc(coupleId).collection('events');

  AimaruEvent buildExisting() => AimaruEvent(
        id: 'event-1',
        coupleId: coupleId,
        title: '水族館デート',
        date: DateTime(2026, 9, 1, 10, 0),
        endDate: DateTime(2026, 9, 1, 12, 0),
        type: EventType.date,
        createdBy: meUid,
      );

  // EventFormScreenはpushして開く画面のため、遷移元の画面からpushして開き、
  // 保存後にpopされて遷移元へ戻ったかどうかまで含めて検証する。
  Future<void> openForm(
    WidgetTester tester, {
    AimaruEvent? existing,
    EventService? eventServiceOverride,
    StorageService? storageService,
    GoogleCalendarService? calendarService,
    SettingsService? settingsService,
    List<File>? initialImages,
    Future<List<XFile>> Function()? pickImages,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => EventFormScreen(
                  coupleId: coupleId,
                  existing: existing,
                  eventServiceOverride: eventServiceOverride ?? eventService,
                  storageServiceOverride: storageService,
                  calendarServiceOverride: calendarService,
                  settingsServiceOverride: settingsService,
                  initialImagesForTest: initialImages,
                  pickImagesOverride: pickImages,
                ),
              )),
              child: const Text('起点画面'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('起点画面'));
    await tester.pumpAndSettle();
  }

  testWidgets('タイトル・場所・メモは文字数の上限を超えて入力できない', (tester) async {
    await openForm(tester);

    TextField fieldWithHint(String hint) => tester.widget<TextField>(find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == hint));

    await tester.enterText(find.widgetWithText(TextField, '').first, 'あ' * 200);
    await tester.pump();
    expect(fieldWithHint('タイトル（例: 水族館デート）').controller!.text.length,
        EventFormScreen.titleMaxLength);

    await tester.scrollUntilVisible(find.text('メモ（任意）'), 100,
        scrollable: find.byType(Scrollable).first);
    await tester.enterText(find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '例: 新江ノ島水族館'), 'い' * 200);
    await tester.enterText(find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == 'メモを書く...'), 'う' * 2000);
    await tester.pump();
    expect(fieldWithHint('例: 新江ノ島水族館').controller!.text.length,
        EventFormScreen.locationMaxLength);
    expect(fieldWithHint('メモを書く...').controller!.text.length,
        EventFormScreen.memoMaxLength);
  });

  testWidgets('Googleカレンダー同期の既定値の読み出しに失敗しても、例外にならずフォームが開く', (tester) async {
    await openForm(tester, settingsService: _ThrowingSettingsService());

    expect(tester.takeException(), isNull);
    expect(find.text('起点画面'), findsNothing); // フォームが開いている
  });

  testWidgets('既存の写真が読み込めないときは、サムネが空白ではなく読み込み失敗の表示になる', (tester) async {
    tester.view.physicalSize = const Size(1080, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final existing = buildExisting().copyWith(imageUrls: ['https://example.invalid/a.jpg']);
    await openForm(tester, existing: existing);
    await tester.pumpAndSettle();

    expect(find.byType(ImageLoadError), findsOneWidget);
  });

  testWidgets('写真追加ボタンはスクリーンリーダー向けに「写真を追加」ラベルのボタンとして公開される', (tester) async {
    tester.view.physicalSize = const Size(1080, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final handle = tester.ensureSemantics();
    await openForm(tester);

    expect(
      tester.getSemantics(find.bySemanticsLabel('写真を追加')),
      matchesSemantics(label: '写真を追加', isButton: true, hasTapAction: true),
    );
    handle.dispose();
  });

  testWidgets('設定で既定がONなら新規作成フォームのGoogle同期スイッチがONになる', (tester) async {
    SharedPreferences.setMockInitialValues({'default_sync_google_calendar': true});
    tester.view.physicalSize = const Size(1080, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await openForm(tester);

    final switches = tester.widgetList<Switch>(find.byType(Switch)).toList();
    expect(switches.any((s) => s.value), isTrue);
  });

  testWidgets('タイトルが空のまま保存するとバリデーションメッセージが出て保存されない', (tester) async {
    await openForm(tester);

    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('タイトルを入力してください'), findsOneWidget);
    expect((await eventsRef().get()).docs, isEmpty);
    expect(find.text('新しい予定'), findsOneWidget);
  });

  testWidgets('何も入力せずに戻る操作をしても、確認なしで閉じる', (tester) async {
    await openForm(tester);

    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('入力を破棄しますか？'), findsNothing);
    expect(find.text('起点画面'), findsOneWidget);
  });

  testWidgets('入力途中で戻る操作をすると確認が出て、「編集を続ける」ならフォームに留まる', (tester) async {
    await openForm(tester);
    await tester.enterText(find.byType(TextField).first, '水族館デート');

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('入力を破棄しますか？'), findsOneWidget);

    await tester.tap(find.text('編集を続ける'));
    await tester.pumpAndSettle();

    expect(find.text('新しい予定'), findsOneWidget);
    expect(find.text('水族館デート'), findsOneWidget);
  });

  testWidgets('入力途中で戻る操作をして「破棄する」を選ぶと、保存されずに閉じる', (tester) async {
    await openForm(tester);
    await tester.enterText(find.byType(TextField).first, '水族館デート');

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('破棄する'));
    await tester.pumpAndSettle();

    expect(find.text('起点画面'), findsOneWidget);
    expect((await eventsRef().get()).docs, isEmpty);
  });

  testWidgets('タイトルを入力して保存すると予定が作成され、前の画面に戻る', (tester) async {
    await openForm(tester);

    await tester.enterText(find.byType(TextField).first, '水族館デート');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    final docs = (await eventsRef().get()).docs;
    expect(docs, hasLength(1));
    expect(docs.first.data()['title'], '水族館デート');
    expect(docs.first.data()['createdBy'], meUid);
    expect(find.text('起点画面'), findsOneWidget);
  });

  testWidgets('既存の予定を編集すると、内容がFirestoreへ反映される', (tester) async {
    final existing = buildExisting();
    await eventsRef().doc(existing.id).set(existing.toMap());

    await openForm(tester, existing: existing);

    expect(find.text('水族館デート'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, '花火大会');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    final doc = await eventsRef().doc(existing.id).get();
    expect(doc.data()!['title'], '花火大会');
    expect(find.text('起点画面'), findsOneWidget);
  });

  testWidgets('保存に失敗した場合はエラーメッセージを表示し、再度保存できる状態に戻す', (tester) async {
    final failingService = _ThrowingEventService(firestore: db, uid: meUid);
    await openForm(tester, eventServiceOverride: failingService);

    await tester.enterText(find.byType(TextField).first, '水族館デート');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('保存に失敗しました。もう一度お試しください'), findsOneWidget);
    // popされず、保存ボタンが再度押せる状態（_saving == false）に戻っている
    expect(find.text('新しい予定'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '保存'), findsOneWidget);
  });

  testWidgets('「自分だけに表示」をONにして保存すると、visibilityがprivateとして保存される', (tester) async {
    await openForm(tester);

    await tester.enterText(find.byType(TextField).first, '内緒の予定');
    await tester.tap(find.byType(Switch).at(2)); // 「自分だけに表示（相手には見えません）」
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    final docs = (await eventsRef().get()).docs;
    expect(docs.first.data()['visibility'], 'private');
  });

  testWidgets('Googleカレンダー同期をONにして保存すると、pushEventが呼ばれgoogleCalendarEventIdが保存される', (tester) async {
    // フォーム末尾の「Googleカレンダーに同期」トグルまで、スクロールせず
    // 一画面に収まるよう十分な高さを確保する
    // （TextFieldのEditableTextも内部にScrollableを持つため、
    // Scrollableが複数存在しscrollUntilVisibleでは一意に特定できない）。
    tester.view.physicalSize = const Size(1080, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final calendarService = _FakeGoogleCalendarService(
      pushEventImpl: (event) async => 'gcal-event-1',
    );
    await openForm(tester, calendarService: calendarService);

    await tester.enterText(find.byType(TextField).first, '水族館デート');
    await tester.tap(find.byType(Switch).at(3)); // 「Googleカレンダーに同期」
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    final docs = (await eventsRef().get()).docs;
    expect(docs.first.data()['googleCalendarEventId'], 'gcal-event-1');
  });

  testWidgets('新しい画像を選択済みの状態で保存すると、アップロードされURLが保存される', (tester) async {
    final storageService = _FakeStorageService(
      (coupleId, eventId, file) async => 'https://example.com/${file.path}',
    );
    await openForm(
      tester,
      storageService: storageService,
      initialImages: [File('fake/photo.jpg')],
    );

    await tester.enterText(find.byType(TextField).first, '水族館デート');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    final docs = (await eventsRef().get()).docs;
    expect(docs.first.data()['imageUrls'], ['https://example.com/fake/photo.jpg']);
  });

  testWidgets('写真の選択が失敗しても例外にならず、案内を出してフォームに留まる', (tester) async {
    await openForm(
      tester,
      pickImages: () async => throw Exception('photo_access_denied'),
    );

    await tester.scrollUntilVisible(
      find.byIcon(Icons.add_photo_alternate_outlined),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.drag(find.byType(ListView).first, const Offset(0, -150));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.add_photo_alternate_outlined));
    await tester.pump();
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('写真を選べませんでした。写真へのアクセス許可を確認してもう一度お試しください'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '保存'), findsOneWidget);
  });
}
