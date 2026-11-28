import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

import 'package:aimaru/models/models.dart';
import 'package:aimaru/screens/bug_report_screen.dart';
import 'package:aimaru/services/bug_report_service.dart';
import 'package:aimaru/services/storage_service.dart';
import 'package:aimaru/widgets/image_load_error.dart';

// StorageServiceは本番実装がFirebaseStorage.instanceに触れるため、
// アップロード先だけを差し替えたフェイクをサブクラスとして用意する。
class _FakeStorageService extends StorageService {
  final Future<String> Function(String reportId, File file) uploadBugReportImageImpl;
  _FakeStorageService(this.uploadBugReportImageImpl);

  @override
  Future<String> uploadBugReportImage(String reportId, File file) =>
      uploadBugReportImageImpl(reportId, file);
}

void main() {
  // myReportsStreamOverrideを渡さないと、BugReportServiceがwatchMyReports()経由で
  // 実際のFirebaseへ触れてしまう（テストでは未初期化なので落ちる）。
  // 送信フォーム自体を検証するテストでは一覧の中身に興味が無いので、
  // 空のストリームを既定値として渡しておく。
  Widget wrap(
    BugReportService service, {
    Stream<List<BugReportRecord>>? myReportsStreamOverride,
    StorageService? storageService,
    List<File>? initialImages,
    Future<List<XFile>> Function(int limit)? pickImages,
  }) =>
      MaterialApp(
        home: BugReportScreen(
          serviceOverride: service,
          storageServiceOverride: storageService,
          myReportsStreamOverride: myReportsStreamOverride ?? Stream.value(const []),
          initialImagesForTest: initialImages,
          pickImagesOverride: pickImages,
        ),
      );

  testWidgets('受理されたらフィールドをクリアしメッセージを表示する', (tester) async {
    final service = BugReportService(invoke: (data) async {
      return {'accepted': true, 'classification': 'bug', 'summary': '要約'};
    });
    await tester.pumpWidget(wrap(service));

    await tester.enterText(find.byType(TextField), 'カレンダーが表示されないバグがあります');
    await tester.tap(find.widgetWithText(FilledButton, '送信する'));
    await tester.pumpAndSettle();

    expect(find.textContaining('バグ報告として受け付けました'), findsOneWidget);
    expect(find.text('カレンダーが表示されないバグがあります'), findsNothing);
  });

  testWidgets('feature_requestとして受理された場合は機能要望と表示する', (tester) async {
    final service = BugReportService(invoke: (data) async {
      return {'accepted': true, 'classification': 'feature_request', 'summary': '要約'};
    });
    await tester.pumpWidget(wrap(service));

    await tester.enterText(find.byType(TextField), 'ダークモードを追加してほしいです');
    await tester.tap(find.widgetWithText(FilledButton, '送信する'));
    await tester.pumpAndSettle();

    expect(find.textContaining('機能要望として受け付けました'), findsOneWidget);
  });

  testWidgets('拒否された場合はエラーではなく判定結果のメッセージを表示する', (tester) async {
    final service = BugReportService(invoke: (data) async {
      return {'accepted': false, 'classification': 'invalid', 'summary': ''};
    });
    await tester.pumpWidget(wrap(service));

    await tester.enterText(find.byType(TextField), 'アプリと無関係な内容を送ってみます');
    await tester.tap(find.widgetWithText(FilledButton, '送信する'));
    await tester.pumpAndSettle();

    expect(find.textContaining('判定できませんでした'), findsOneWidget);
  });

  testWidgets('短すぎる入力はサーバーへ送らずにエラーメッセージを表示する', (tester) async {
    var called = false;
    final service = BugReportService(invoke: (data) async {
      called = true;
      return {'accepted': true, 'classification': 'bug', 'summary': ''};
    });
    await tester.pumpWidget(wrap(service));

    await tester.enterText(find.byType(TextField), 'あ');
    await tester.tap(find.widgetWithText(FilledButton, '送信する'));
    await tester.pumpAndSettle();

    expect(called, isFalse);
    expect(find.textContaining(kBugReportEmptyMessage), findsOneWidget);
  });

  testWidgets('送信中はボタンが無効化され、進捗表示になる', (tester) async {
    final service = BugReportService(invoke: (data) async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return {'accepted': true, 'classification': 'bug', 'summary': ''};
    });
    await tester.pumpWidget(wrap(service));

    await tester.enterText(find.byType(TextField), 'カレンダーが表示されないバグがあります');
    await tester.tap(find.widgetWithText(FilledButton, '送信する'));
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNull);

    await tester.pumpAndSettle();
  });

  testWidgets('送信失敗時はエラーメッセージを表示する', (tester) async {
    final service = BugReportService(invoke: (data) async {
      throw Exception('通信エラー');
    });
    await tester.pumpWidget(wrap(service));

    await tester.enterText(find.byType(TextField), 'カレンダーが表示されないバグがあります');
    await tester.tap(find.widgetWithText(FilledButton, '送信する'));
    await tester.pumpAndSettle();

    expect(find.text(kBugReportUnknownMessage), findsOneWidget);
  });

  BugReportService dummyService() => BugReportService(invoke: (data) async => {});

  testWidgets('自分の報告が無ければ案内文を表示する', (tester) async {
    await tester.pumpWidget(wrap(dummyService(), myReportsStreamOverride: Stream.value(const [])));
    await tester.pump();

    expect(find.text('まだ報告はありません'), findsOneWidget);
  });

  testWidgets('報告一覧を状況バッジ付きで表示する', (tester) async {
    final reports = [
      BugReportRecord(
        id: 'r1',
        summary: 'カレンダーが表示されない',
        classification: 'bug',
        status: 'in_progress',
        createdAt: DateTime(2026, 1, 1),
      ),
      BugReportRecord(
        id: 'r2',
        summary: 'ダークモードが欲しい',
        classification: 'feature_request',
        status: 'done',
        createdAt: DateTime(2026, 1, 2),
        prNumber: 42,
      ),
    ];
    await tester.pumpWidget(wrap(dummyService(), myReportsStreamOverride: Stream.value(reports)));
    await tester.pump();

    expect(find.text('カレンダーが表示されない'), findsOneWidget);
    expect(find.text('対応中'), findsOneWidget);
    expect(find.text('ダークモードが欲しい'), findsOneWidget);
    expect(find.text('対応済み'), findsOneWidget);
  });

  testWidgets('送った報告の添付画像が読み込めないときは、空白ではなく読み込み失敗の表示にする', (tester) async {
    final reports = [
      BugReportRecord(
        id: 'r1',
        summary: '画像付きの報告',
        classification: 'bug',
        status: 'pending',
        createdAt: DateTime(2026, 1, 1),
        imageUrls: const ['https://example.invalid/a.jpg'],
      ),
    ];
    await tester.pumpWidget(wrap(dummyService(), myReportsStreamOverride: Stream.value(reports)));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.byType(ImageLoadError), findsOneWidget);
  });

  testWidgets('見送られた報告には大まかな理由を表示する', (tester) async {
    final reports = [
      BugReportRecord(
        id: 'r1',
        summary: '見送られた要望',
        classification: 'feature_request',
        status: 'rejected',
        rejectCategory: 'already_done',
        createdAt: DateTime(2026, 1, 1),
      ),
    ];
    await tester.pumpWidget(wrap(dummyService(), myReportsStreamOverride: Stream.value(reports)));
    await tester.pump();

    expect(find.text('見送り'), findsOneWidget);
    expect(find.text(describeBugReportRejectCategory('already_done')), findsOneWidget);
  });

  testWidgets('報告一覧の読み込みに失敗したら無限ローディングではなくエラー表示にする', (tester) async {
    final controller = StreamController<List<BugReportRecord>>();
    await tester.pumpWidget(wrap(dummyService(), myReportsStreamOverride: controller.stream));

    controller.addError(Exception('PERMISSION_DENIED'));
    await tester.pump();

    expect(find.textContaining('読み込みに失敗'), findsOneWidget);

    await controller.close();
  });

  group('画像添付', () {
    testWidgets('画像を選んでいない状態では追加ボタンが1つ表示される', (tester) async {
      await tester.pumpWidget(wrap(dummyService()));

      expect(find.byIcon(Icons.add_photo_alternate_outlined), findsOneWidget);
    });

    testWidgets('追加ボタンは読み上げラベル付きのボタンで、タップの波紋を持つ', (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(wrap(dummyService()));

      expect(find.bySemanticsLabel('画像を追加'), findsOneWidget);
      expect(
        tester.getSemantics(find.bySemanticsLabel('画像を追加')),
        matchesSemantics(
          label: '画像を追加',
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          hasTapAction: true,
        ),
      );
      expect(
        find.ancestor(
          of: find.byIcon(Icons.add_photo_alternate_outlined),
          matching: find.byType(InkWell),
        ),
        findsOneWidget,
      );
      handle.dispose();
    });

    testWidgets('上限（5件）まで選んでいると追加ボタンが消える', (tester) async {
      final images = List.generate(5, (i) => File('fake/$i.jpg'));
      await tester.pumpWidget(wrap(dummyService(), initialImages: images));

      expect(find.byIcon(Icons.add_photo_alternate_outlined), findsNothing);
    });

    testWidgets('選んだ画像はサムネイルとして表示され、×で個別に取り除ける', (tester) async {
      final images = [File('fake/a.jpg'), File('fake/b.jpg')];
      await tester.pumpWidget(wrap(dummyService(), initialImages: images));

      expect(find.byType(Image), findsNWidgets(2));

      await tester.tap(find.byIcon(Icons.close).first);
      await tester.pump();

      expect(find.byType(Image), findsOneWidget);
      // 1件取り除いたので追加ボタンが復活する
      expect(find.byIcon(Icons.add_photo_alternate_outlined), findsOneWidget);
    });

    testWidgets('受理され画像もあれば、アップロードしてreportIdに紐付けて送信する', (tester) async {
      Map<String, dynamic>? attachedData;
      final uploadedReportIds = <String>[];
      final service = BugReportService(
        invoke: (data) async =>
            {'accepted': true, 'classification': 'bug', 'summary': '要約', 'id': 'report-xyz'},
        invokeAttachImages: (data) async {
          attachedData = data;
          return {'ok': true};
        },
      );
      final storage = _FakeStorageService((reportId, file) async {
        uploadedReportIds.add(reportId);
        return 'https://example.com/${file.path.split('/').last}';
      });
      final images = [File('fake/a.jpg'), File('fake/b.jpg')];

      await tester.pumpWidget(wrap(service, storageService: storage, initialImages: images));
      await tester.enterText(find.byType(TextField), 'カレンダーが表示されないバグがあります');
      await tester.tap(find.widgetWithText(FilledButton, '送信する'));
      await tester.pumpAndSettle();

      expect(uploadedReportIds, ['report-xyz', 'report-xyz']);
      expect(attachedData?['reportId'], 'report-xyz');
      expect(attachedData?['imageUrls'], ['https://example.com/a.jpg', 'https://example.com/b.jpg']);
      expect(find.textContaining('バグ報告として受け付けました'), findsOneWidget);
      // 送信成功後は画像もクリアされる
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('画像の添付に失敗しても、報告自体は受理されたことを案内する', (tester) async {
      final service = BugReportService(
        invoke: (data) async =>
            {'accepted': true, 'classification': 'bug', 'summary': '要約', 'id': 'report-xyz'},
        invokeAttachImages: (data) async => throw Exception('アップロード失敗'),
      );
      final storage = _FakeStorageService((reportId, file) async => 'https://example.com/a.jpg');
      final images = [File('fake/a.jpg')];

      await tester.pumpWidget(wrap(service, storageService: storage, initialImages: images));
      await tester.enterText(find.byType(TextField), 'カレンダーが表示されないバグがあります');
      await tester.tap(find.widgetWithText(FilledButton, '送信する'));
      await tester.pumpAndSettle();

      expect(find.textContaining('画像の添付に失敗しました'), findsOneWidget);
    });

    testWidgets('画像を選んでいなければStorageServiceに一切触れない', (tester) async {
      final service = BugReportService(invoke: (data) async =>
          {'accepted': true, 'classification': 'bug', 'summary': '要約', 'id': 'report-xyz'});
      var uploadCalled = false;
      final storage = _FakeStorageService((reportId, file) async {
        uploadCalled = true;
        return 'https://example.com/a.jpg';
      });

      await tester.pumpWidget(wrap(service, storageService: storage));
      await tester.enterText(find.byType(TextField), 'カレンダーが表示されないバグがあります');
      await tester.tap(find.widgetWithText(FilledButton, '送信する'));
      await tester.pumpAndSettle();

      expect(uploadCalled, isFalse);
    });
  });

  testWidgets('写真の選択が失敗しても例外にならず、案内を出す', (tester) async {
    await tester.pumpWidget(wrap(
      dummyService(),
      pickImages: (_) async => throw Exception('photo_access_denied'),
    ));

    await tester.tap(find.byIcon(Icons.add_photo_alternate_outlined));
    await tester.pump();
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('写真を選べませんでした。写真へのアクセス許可を確認してもう一度お試しください'), findsOneWidget);
  });
}
