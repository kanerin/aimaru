import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aimaru/models/models.dart';
import 'package:aimaru/screens/todos_screen.dart';
import 'package:aimaru/services/todo_service.dart';

// やりたいことリストがストリームエラーで無限ローディングのまま固まらないことを確かめる。
//
// 本番でfirestore.rulesがデプロイされておらず、todosコレクションの読み取りが
// 権限エラーになったまま画面が永久にスピナーで固まる不具合が実際に発生した
// （StreamBuilderがhasDataだけを見てhasErrorを見ていなかったため）。
void main() {
  Widget wrap(
    Stream<List<TodoItem>> stream, {
    TodoService? todoService,
    NavigatorObserver? observer,
    String currentUid = 'u1',
    Widget Function(String)? eventFormBuilder,
  }) =>
      MaterialApp(
        navigatorObservers: observer != null ? [observer] : [],
        home: TodosScreen(
          coupleId: 'couple-1',
          todosStreamOverride: stream,
          todoServiceOverride: todoService,
          currentUidOverride: currentUid,
          eventFormBuilderOverride: eventFormBuilder,
        ),
      );

  final sampleTodo = TodoItem(
    id: 't1',
    coupleId: 'couple-1',
    text: '温泉に行く',
    createdBy: 'u1',
    createdAt: DateTime(2026, 1, 1),
  );

  testWidgets('データが来る前はローディング表示', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream));

    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await controller.close();
  });

  testWidgets('ストリームがエラーになったら無限ローディングではなくエラー表示にする', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.addError(Exception('PERMISSION_DENIED'));
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('読み込みに失敗'), findsOneWidget);

    await controller.close();
  });

  testWidgets('エラー表示の「再読み込み」でストリームを張り直し、データが来れば一覧に戻る', (tester) async {
    final controller = StreamController<List<TodoItem>>.broadcast();
    await tester.pumpWidget(wrap(controller.stream));

    controller.addError(Exception('unavailable'));
    await tester.pump();
    expect(find.text('再読み込み'), findsOneWidget);

    await tester.tap(find.text('再読み込み'));
    await tester.pump();
    // 張り直し直後はエラーを消してローディングに戻る。
    expect(find.textContaining('読み込みに失敗'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    controller.add([sampleTodo]);
    await tester.pump();
    expect(find.text('温泉に行く'), findsOneWidget);

    await controller.close();
  });

  testWidgets('データが来たら一覧を表示する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add([
      TodoItem(
        id: 't1',
        coupleId: 'couple-1',
        text: '温泉に行く',
        createdBy: 'u1',
        createdAt: DateTime(2026, 1, 1),
      ),
    ]);
    await tester.pump();

    expect(find.text('温泉に行く'), findsOneWidget);

    await controller.close();
  });

  testWidgets('タイトルをタップするとカレンダー登録画面に遷移する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    final observer = _RecordingNavigatorObserver();
    await tester.pumpWidget(wrap(controller.stream, observer: observer));

    controller.add([sampleTodo]);
    await tester.pump();

    // カレンダー登録画面(EventFormScreen)自体はFirebase初期化なしには
    // ビルドできないため、遷移が発生したこと（pushされたこと）だけを見る。
    await tester.tap(find.text('温泉に行く'));

    expect(observer.pushedCount, 1);

    await controller.close();
  });

  testWidgets('登録済み(addedToCalendar)のTODOは「登録済み」バッジが出て再タップしても遷移しない', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    final observer = _RecordingNavigatorObserver();
    await tester.pumpWidget(wrap(controller.stream, observer: observer));

    controller.add([
      TodoItem(
        id: 't1',
        coupleId: 'couple-1',
        text: '水族館',
        createdBy: 'u1',
        createdAt: DateTime(2026, 1, 1),
        addedToCalendar: true,
      ),
    ]);
    await tester.pump();

    expect(find.text('登録済み'), findsOneWidget);

    // 重複した予定が増えるのを防ぐため、登録済みのものを再タップしても
    // カレンダー登録画面へは遷移しない。
    await tester.tap(find.text('水族館'));
    expect(observer.pushedCount, 0);

    await controller.close();
  });

  testWidgets('未登録のTODOには「登録済み」バッジが出ない', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add([sampleTodo]);
    await tester.pump();

    expect(find.text('登録済み'), findsNothing);

    await controller.close();
  });

  testWidgets('削除ボタンは確認をとってから消す（キャンセルすれば残る）', (tester) async {
    final db = FakeFirebaseFirestore();
    final service = TodoService(firestore: db, uid: 'u1');
    await db
        .collection('couples')
        .doc('couple-1')
        .collection('todos')
        .doc('t1')
        .set(sampleTodo.toMap());

    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: service));

    controller.add([sampleTodo]);
    await tester.pump();

    Future<DocumentSnapshot<Map<String, dynamic>>> storedDoc() => db
        .collection('couples')
        .doc('couple-1')
        .collection('todos')
        .doc('t1')
        .get();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.textContaining('元に戻せません'), findsOneWidget);

    await tester.tap(find.text('キャンセル'));
    await tester.pumpAndSettle();
    expect((await storedDoc()).exists, isTrue, reason: 'キャンセルでは消さない');

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('削除'));
    await tester.pumpAndSettle();

    expect((await storedDoc()).exists, isFalse);

    await controller.close();
  });

  testWidgets('チェックボックスを押すとTodoServiceのsetDoneが呼ばれる', (tester) async {
    final db = FakeFirebaseFirestore();
    final service = TodoService(firestore: db, uid: 'u1');
    await db
        .collection('couples')
        .doc('couple-1')
        .collection('todos')
        .doc('t1')
        .set(sampleTodo.toMap());

    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: service));

    controller.add([sampleTodo]);
    await tester.pump();

    await tester.tap(find.byType(Checkbox));
    await tester.pump();

    final doc = await db
        .collection('couples')
        .doc('couple-1')
        .collection('todos')
        .doc('t1')
        .get();
    expect(doc.data()!['done'], isTrue);

    await controller.close();
  });

  testWidgets('削除ボタンのツールチップに項目名が入り、スクリーンリーダーで区別できる', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream));

    controller.add([sampleTodo]);
    await tester.pump();

    expect(find.byTooltip('「温泉に行く」を削除'), findsOneWidget);

    await controller.close();
  });

  testWidgets('興味ありボタンを押すと自分のuidがlikedByに入る（TodoServiceのtoggleLikeが呼ばれる）', (tester) async {
    final db = FakeFirebaseFirestore();
    final service = TodoService(firestore: db, uid: 'u1');
    await db
        .collection('couples')
        .doc('couple-1')
        .collection('todos')
        .doc('t1')
        .set(sampleTodo.toMap());

    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: service, currentUid: 'u1'));

    controller.add([sampleTodo]);
    await tester.pump();

    expect(find.byIcon(Icons.favorite_border), findsOneWidget);
    expect(find.byIcon(Icons.favorite), findsNothing);

    await tester.tap(find.byIcon(Icons.favorite_border));
    await tester.pump();

    final doc = await db
        .collection('couples')
        .doc('couple-1')
        .collection('todos')
        .doc('t1')
        .get();
    expect(doc.data()!['likedBy'], ['u1']);

    await controller.close();
  });

  testWidgets('追加に失敗したら入力欄の文字列を戻してエラーを表示する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: _ThrowingTodoService()));

    controller.add(const []);
    await tester.pump();

    await tester.enterText(find.byType(TextField), '温泉に行く');
    await tester.tap(find.byIcon(Icons.add));
    await tester.pump();

    expect(find.text('追加に失敗しました。もう一度お試しください'), findsOneWidget);
    expect(find.text('温泉に行く'), findsOneWidget, reason: '失敗したら入力欄に文字列を戻す');

    await controller.close();
  });

  testWidgets('削除に失敗したらエラーを表示する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: _ThrowingTodoService()));

    controller.add([sampleTodo]);
    await tester.pump();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('削除'));
    await tester.pumpAndSettle();

    expect(find.text('削除に失敗しました。もう一度お試しください'), findsOneWidget);

    await controller.close();
  });

  testWidgets('完了チェックの更新に失敗したらエラーを表示する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: _ThrowingTodoService()));

    controller.add([sampleTodo]);
    await tester.pump();

    await tester.tap(find.byType(Checkbox));
    await tester.pump();

    expect(find.text('更新に失敗しました。もう一度お試しください'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await controller.close();
  });

  testWidgets('興味ありの更新に失敗したらエラーを表示する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, todoService: _ThrowingTodoService()));

    controller.add([sampleTodo]);
    await tester.pump();

    await tester.tap(find.byIcon(Icons.favorite_border));
    await tester.pump();

    expect(find.text('更新に失敗しました。もう一度お試しください'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await controller.close();
  });

  testWidgets('カレンダー登録後に「登録済み」マークの更新が失敗したらエラーを表示する', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(
      controller.stream,
      todoService: _ThrowingTodoService(),
      eventFormBuilder: (_) => Builder(
        builder: (ctx) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存'),
          ),
        ),
      ),
    ));
    controller.add([sampleTodo]);
    await tester.pump();

    await tester.tap(find.text('温泉に行く'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.textContaining('「登録済み」表示を更新できませんでした'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await controller.close();
  });

  testWidgets('自分が既に興味ありを付けているTodoは塗りつぶしハートで表示される', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream, currentUid: 'u1'));

    controller.add([
      TodoItem(
        id: 't1',
        coupleId: 'couple-1',
        text: '水族館',
        createdBy: 'u1',
        createdAt: DateTime(2026, 1, 1),
        likedBy: const ['u1', 'u2'],
      ),
    ]);
    await tester.pump();

    expect(find.byIcon(Icons.favorite), findsOneWidget);
    expect(find.byIcon(Icons.favorite_border), findsNothing);
    expect(find.text('2'), findsOneWidget);

    await controller.close();
  });

  testWidgets('追加欄は上限を超える文字数を入力できず、カウンターも出さない', (tester) async {
    final controller = StreamController<List<TodoItem>>();
    await tester.pumpWidget(wrap(controller.stream));
    controller.add(const []);
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'あ' * (TodosScreen.inputMaxLength + 50));
    await tester.pump();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text.length, TodosScreen.inputMaxLength);
    expect(find.text('${TodosScreen.inputMaxLength}/${TodosScreen.inputMaxLength}'), findsNothing);

    await controller.close();
  });

}

class _ThrowingTodoService extends TodoService {
  _ThrowingTodoService() : super(firestore: FakeFirebaseFirestore(), uid: 'u1');

  @override
  Future<TodoItem> addTodo(String coupleId, String text) {
    throw Exception('firestore unavailable');
  }

  @override
  Future<void> deleteTodo(TodoItem todo) {
    throw Exception('firestore unavailable');
  }

  @override
  Future<void> setDone(TodoItem todo, bool done) {
    throw Exception('firestore unavailable');
  }

  @override
  Future<void> toggleLike(TodoItem todo, String uid) {
    throw Exception('firestore unavailable');
  }

  @override
  Future<void> markAddedToCalendar(TodoItem todo) {
    throw Exception('firestore unavailable');
  }
}

class _RecordingNavigatorObserver extends NavigatorObserver {
  int pushedCount = 0;

  @override
  void didPush(Route route, Route? previousRoute) {
    // 最初のpushはTodosScreen自体のホームルートなので数えない。
    if (previousRoute != null) pushedCount++;
  }
}
