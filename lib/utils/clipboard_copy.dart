import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// クリップボードへコピーする。プラットフォーム側の失敗（端末がクリップボードへの
// 書き込みを拒否した等）は、拾い手のない非同期例外にせず false で返す。
// 呼び出し側は結果を見て「コピーしました」と「コピーできませんでした」を出し分ける。
Future<bool> copyToClipboard(String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  } catch (e) {
    debugPrint('copyToClipboard failed: $e');
    return false;
  }
}

const copyFailedMessage = 'コピーできませんでした。もう一度お試しください';
