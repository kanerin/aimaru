import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aimaru/utils/clipboard_copy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('コピーできたらtrueを返し、テキストをクリップボードへ渡す', () async {
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });

    expect(await copyToClipboard('ABC123'), isTrue);
    expect(copied, 'ABC123');
  });

  test('プラットフォーム側が失敗しても例外にせずfalseを返す', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      throw PlatformException(code: 'denied');
    });

    expect(await copyToClipboard('ABC123'), isFalse);
  });
}
