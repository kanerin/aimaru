import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:image_picker/image_picker.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:intl/intl.dart';
import '../models/models.dart';
import '../services/chat_service.dart';
import '../services/storage_service.dart';
import '../services/couple_service.dart';
import '../services/image_save_service.dart';
import '../utils/app_theme.dart';
import '../utils/clipboard_copy.dart';
import '../utils/chat_date_divider.dart';
import '../utils/chat_read_status.dart';
import '../widgets/circular_action_button.dart';
import '../widgets/image_load_error.dart';
import 'image_detail_screen.dart';

// ── カップル間の通常チャット（AIチャットとは別）───────
class ChatScreen extends StatefulWidget {
  final String coupleId;
  // ホーム画面のIndexedStackはタブを離れてもこの画面をマウントしたまま
  // 保持する（main.dart参照）ため、「表示中のタブかどうか」は親から
  // 明示的に渡してもらう必要がある。
  final bool isActive;
  // テストからFirebaseに触れずに検証するためのオーバーライド（本番の呼び出しはそのまま）。
  final ChatService? chatServiceOverride;
  final CoupleService? coupleServiceOverride;
  final String? currentUidOverride;
  final Stream<List<ChatMessage>>? messagesStreamOverride;
  final Stream<List<ChatMessage>>? pinnedStreamOverride;
  // 写真選択（権限拒否などで例外になり得る）を差し替えるテスト用の注入ポイント。
  final Future<XFile?> Function()? pickImageOverride;

  // メッセージ1件の上限。無制限だと貼り付けた長文が吹き出しを埋め尽くすため、
  // 他の入力欄（質問コメントなど）と同様に上限を設ける。
  static const messageMaxLength = 1000;

  const ChatScreen({
    super.key,
    required this.coupleId,
    required this.isActive,
    this.chatServiceOverride,
    this.coupleServiceOverride,
    this.currentUidOverride,
    this.messagesStreamOverride,
    this.pinnedStreamOverride,
    this.pickImageOverride,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  late final _chatService     = widget.chatServiceOverride ?? ChatService();
  final _storageService  = StorageService();
  late final _coupleService   = widget.coupleServiceOverride ?? CoupleService();
  final _imageSaveService = ImageSaveService();
  final _picker          = ImagePicker();
  final _controller      = TextEditingController();
  final _scrollCtrl      = ScrollController();

  // build()の中で作ると、入力のたびの再ビルドで購読し直して履歴が一瞬消える。
  // ストリームは1本だけ作って使い回す。
  late final Stream<List<ChatMessage>> _messagesStream =
      widget.messagesStreamOverride ?? _chatService.watchMessages(widget.coupleId);
  // ピン留め（上部のバナーと一覧）。トーク一覧は直近100件しか読まないので別に読む。
  late final Stream<List<ChatMessage>> _pinnedStream =
      widget.pinnedStreamOverride ?? _chatService.watchPinnedMessages(widget.coupleId);

  String get _myUid => widget.currentUidOverride ?? FirebaseAuth.instance.currentUser!.uid;
  String? _partnerName;
  // パートナーのuidが分かるまでは既読ストリームを作れないためnullable。
  Stream<DateTime?>? _partnerReadStream;
  bool _sendingImage = false;
  // 最後に自動スクロールの判定をした時点の最新メッセージID。ビルダーは既読の更新や
  // 再ビルドのたびに走るので、IDが変わったとき（初回・新着）だけスクロールを考える。
  String? _lastSeenMessageId;
  // ピン留めからメッセージへ飛ぶための、表示中のメッセージ一覧と各行のキー。
  List<ChatMessage> _messages = const [];
  final Map<String, GlobalKey> _messageKeys = {};
  // ピン留めから飛んだ先のメッセージを少しの間だけ目立たせる。
  String? _highlightedId;
  Timer? _highlightTimer;

  // メッセージ一覧を購読し、このタブを表示している間だけ、初回・新着のたびに
  // 自分の既読時刻を更新する（画面を開いている＝既読、が自然なチャットの既読UX）。
  // isActiveを見ずに更新すると、IndexedStackで裏に隠れている間に届いた
  // メッセージまで既読扱いになってしまう（パートナーが見ていないのに
  // 「既読」と出る不具合の原因だった）。
  late final StreamSubscription<List<ChatMessage>> _readMarkerSub;

  @override
  void initState() {
    super.initState();
    _loadPartner();
    _readMarkerSub = _messagesStream.listen(
      (_) {
        if (widget.isActive) {
          _markAsRead();
        }
      },
      // 通信・権限エラーはStreamBuilder側の表示で扱うので、ここでは
      // 拾い手のない例外として落ちないよう握りつぶす。
      onError: (_) {},
    );
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 裏に隠れている間に届いたメッセージも、タブを開いた瞬間に既読にする。
    if (widget.isActive && !oldWidget.isActive) {
      _markAsRead();
    }
  }

  // 既読の更新は結果を待たずに呼ぶ補助的な書き込み。権限・通信エラーやログアウト直後の
  // 失敗が拾い手のない非同期例外にならないよう、ここで受けてログに残すだけにする。
  Future<void> _markAsRead() async {
    try {
      await _chatService.markAsRead(widget.coupleId);
    } catch (e) {
      debugPrint('[トークの既読更新に失敗] $e');
    }
  }

  @override
  void dispose() {
    _readMarkerSub.cancel();
    _highlightTimer?.cancel();
    _controller.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadPartner() async {
    try {
      final couple = await _coupleService.getMyCouple();
      if (couple == null) return;
      final partnerId = couple.memberIds.firstWhere((id) => id != _myUid, orElse: () => '');
      final name = await _coupleService.getPartnerName(couple);
      if (!mounted) return;
      setState(() {
        _partnerName = name;
        if (partnerId.isNotEmpty) {
          _partnerReadStream = _chatService.watchPartnerLastReadAt(widget.coupleId, partnerId);
        }
      });
    } catch (_) {
      // 相手の名前・既読表示は補助情報。権限・通信エラーやログアウト直後に
      // 拾い手のない非同期例外にならないよう握りつぶし、「パートナー」表示のまま続ける。
    }
  }

  Future<void> _send() async {
    final text = _controller.text.trim();
    if (text.isEmpty) return;
    _controller.clear();
    try {
      await _chatService.sendMessage(widget.coupleId, text: text);
    } catch (_) {
      // 送れなかった文章を消したままにすると書き直しになるので、入力欄へ戻す。
      // ただし送信中に新しく打ち始めていたら、そちらを優先して上書きしない。
      if (mounted && _controller.text.isEmpty) {
        _controller.text = text;
        _controller.selection = TextSelection.collapsed(offset: text.length);
      }
      _showSnack('メッセージを送信できませんでした');
      return;
    }
    _scrollToBottom();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _sendImage() async {
    // トーク画面が重くならないよう、送信前に解像度・容量を抑える
    final XFile? file;
    try {
      file = await (widget.pickImageOverride?.call() ??
          _picker.pickImage(
            source: ImageSource.gallery,
            imageQuality: 70,
            maxWidth: 1440,
          ));
    } catch (e) {
      // 写真へのアクセス拒否などで選択自体が失敗しても拾い手のない例外にしない。
      debugPrint('pick chat image failed: $e');
      _showSnack('写真を選べませんでした。写真へのアクセス許可を確認してもう一度お試しください');
      return;
    }
    if (file == null) return;

    setState(() => _sendingImage = true);
    try {
      final url = await _storageService.uploadChatImage(widget.coupleId, File(file.path));
      await _chatService.sendMessage(widget.coupleId, imageUrl: url);
      _scrollToBottom();
    } catch (_) {
      _showSnack('画像を送信できませんでした');
    } finally {
      if (mounted) setState(() => _sendingImage = false);
    }
  }

  Future<void> _copyText(String text) async {
    final ok = await copyToClipboard(text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? 'コピーしました' : copyFailedMessage),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  // 結果を待たずに呼ばれるため、失敗（権限・通信エラー、ログアウト直後）を握らないと
  // 拾い手のない非同期例外になり、押したのに何も起きない状態になる。
  Future<void> _toggleReaction(ChatMessage m, String emoji) async {
    try {
      if (m.reactions[_myUid] == emoji) {
        await _chatService.removeReaction(widget.coupleId, m.id);
      } else {
        await _chatService.setReaction(widget.coupleId, m.id, emoji);
      }
    } catch (e) {
      debugPrint('toggle reaction failed: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('リアクションを付けられませんでした。もう一度お試しください')),
      );
    }
  }

  String _senderName(ChatMessage m) =>
      m.senderId == _myUid ? 'あなた' : (_partnerName ?? 'パートナー');

  static String _pinPreview(ChatMessage m) =>
      m.imageUrl != null && m.text.isEmpty ? '📷 写真' : m.text;

  // 結果を待たずに呼ばれるため、失敗を握ってSnackBarで知らせる（リアクションと同じ）。
  Future<void> _togglePin(ChatMessage m) async {
    try {
      if (m.isPinned) {
        await _chatService.unpinMessage(widget.coupleId, m.id);
        _showSnack('ピン留めを外しました');
      } else {
        await _chatService.pinMessage(widget.coupleId, m.id);
        _showSnack('ピン留めしました。トークの上部からいつでも見返せます');
      }
    } catch (e) {
      debugPrint('toggle pin failed: $e');
      _showSnack(m.isPinned
          ? 'ピン留めを外せませんでした。もう一度お試しください'
          : 'ピン留めできませんでした。もう一度お試しください');
    }
  }

  // ピン留めしたメッセージの位置までトークをスクロールする。一覧は必要な行しか
  // 作らない（ListView.builder）ため、目的の行がまだ作られていなければ位置を
  // 見積もって近くまで飛び、作られたところでその行が見える位置に合わせる。
  // 直近100件より古く、トーク上に読み込まれていないメッセージはfalseを返す。
  Future<bool> _jumpToMessage(ChatMessage target) async {
    final index = _messages.indexWhere((m) => m.id == target.id);
    if (index < 0) return false;
    FocusScope.of(context).unfocus();
    for (var attempt = 0; attempt < 8; attempt++) {
      final targetContext = _messageKeys[target.id]?.currentContext;
      if (targetContext != null && targetContext.mounted) {
        await Scrollable.ensureVisible(
          targetContext,
          alignment: 0.3,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
        if (!mounted) return true;
        setState(() => _highlightedId = target.id);
        _highlightTimer?.cancel();
        _highlightTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => _highlightedId = null);
        });
        return true;
      }
      if (!_scrollCtrl.hasClients) return false;
      final position = _scrollCtrl.position;
      final ratio = _messages.length <= 1 ? 0.0 : index / (_messages.length - 1);
      _scrollCtrl.jumpTo(math.min(position.maxScrollExtent, position.maxScrollExtent * ratio));
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return false;
    }
    return false;
  }

  // バナーをタップしたとき：最新のピン留めへ飛ぶ。トーク上に読み込まれて
  // いない古いメッセージなら、内容を読める一覧を開く。
  Future<void> _openLatestPin(List<ChatMessage> pinned) async {
    final jumped = await _jumpToMessage(pinned.first);
    if (!jumped && mounted) _showPinnedList(pinned);
  }

  Future<void> _showPinnedList(List<ChatMessage> pinned) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.navyCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                child: Text('ピン留め（${pinned.length}件）', style: const TextStyle(
                  fontSize: 15, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
              ),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemCount: pinned.length,
                  separatorBuilder: (_, __) => const Divider(height: 1, color: AppColors.hairline),
                  itemBuilder: (_, i) => _buildPinnedListItem(ctx, pinned[i]),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPinnedListItem(BuildContext sheetContext, ChatMessage m) {
    return InkWell(
      onTap: () async {
        Navigator.pop(sheetContext);
        final jumped = await _jumpToMessage(m);
        if (!jumped) _showSnack('古いメッセージのため、トーク上には表示できません');
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 8, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${_senderName(m)} · ${DateFormat('yyyy/M/d HH:mm').format(m.timestamp)}',
                    style: const TextStyle(fontSize: 11, color: AppColors.textMuted)),
                  const SizedBox(height: 4),
                  if (m.imageUrl != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: CachedNetworkImage(
                          imageUrl: m.imageUrl!, width: 120, height: 90, fit: BoxFit.cover,
                          memCacheWidth: 240,
                          placeholder: (_, __) => Container(width: 120, height: 90, color: AppColors.navySurface),
                          errorWidget: (_, __, ___) => const ImageLoadError(width: 120),
                        ),
                      ),
                    ),
                  if (m.text.isNotEmpty)
                    // 見返すための一覧なので、バナーと違って全文を出す。
                    Text(m.text, style: const TextStyle(
                      fontSize: 13.5, color: AppColors.textPrimary, height: 1.5)),
                ],
              ),
            ),
            IconButton(
              tooltip: 'ピン留めを外す',
              icon: const Icon(Icons.close, size: 18, color: AppColors.textMuted),
              onPressed: () {
                Navigator.pop(sheetContext);
                _togglePin(m);
              },
            ),
          ],
        ),
      ),
    );
  }

  // トークの上部に出す、最新のピン留め1件のバナー（LINEのアナウンスに近い）。
  // 補助的な表示なので、読み込み中・失敗時・0件のときは何も出さずにトークを使わせる。
  Widget _buildPinnedBanner() {
    return StreamBuilder<List<ChatMessage>>(
      stream: _pinnedStream,
      builder: (context, snap) {
        if (snap.hasError) {
          debugPrint('[ピン留めの読み込みに失敗] ${snap.error}');
          return const SizedBox.shrink();
        }
        final pinned = snap.data ?? const <ChatMessage>[];
        if (pinned.isEmpty) return const SizedBox.shrink();
        final latest = pinned.first;
        return Material(
          color: AppColors.navyCard,
          child: InkWell(
            onTap: () => _openLatestPin(pinned),
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
              decoration: const BoxDecoration(
                border: Border(bottom: BorderSide(color: AppColors.hairline)),
              ),
              child: Row(children: [
                Icon(Icons.push_pin, size: 16, color: appAccent(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _pinPreview(latest),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: AppColors.textPrimary),
                  ),
                ),
                TextButton(
                  onPressed: () => _showPinnedList(pinned),
                  child: Text(pinned.length > 1 ? '一覧（${pinned.length}）' : '一覧',
                    style: const TextStyle(fontSize: 12)),
                ),
              ]),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showReactionPicker(ChatMessage m) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.navyCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: 12,
                children: ChatService.quickReactionEmojis.map((emoji) {
                  final mine = m.reactions[_myUid] == emoji;
                  return Semantics(
                    button: true,
                    selected: mine,
                    label: '$emojiでリアクション',
                    excludeSemantics: true,
                    child: GestureDetector(
                    onTap: () {
                      Navigator.pop(ctx);
                      _toggleReaction(m, emoji);
                    },
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: mine
                            ? appAccent(context).withValues(alpha: 0.25)
                            : Colors.transparent,
                        shape: BoxShape.circle,
                      ),
                      child: Text(emoji, style: const TextStyle(fontSize: 24)),
                    ),
                    ),
                  );
                }).toList(),
              ),
              const Divider(height: 24, color: AppColors.hairline),
              ListTile(
                leading: Icon(m.isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                    color: AppColors.textSecond),
                title: Text(m.isPinned ? 'ピン留めを外す' : 'ピン留め'),
                onTap: () {
                  Navigator.pop(ctx);
                  _togglePin(m);
                },
              ),
              if (m.imageUrl == null)
                ListTile(
                  leading: const Icon(Icons.copy_rounded, color: AppColors.textSecond),
                  title: const Text('コピー'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _copyText(m.text);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _openImageDetail(String url) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ImageDetailScreen(imageUrl: url)),
    );
  }

  Future<void> _saveImageToDevice(String url) async {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('保存中...'), duration: Duration(seconds: 1)),
    );
    final ok = await _imageSaveService.saveFromUrl(url);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? '画像を保存しました' : '保存に失敗しました'),
        backgroundColor: ok ? AppColors.success : null,
      ),
    );
  }

  // 新着メッセージが届いたときの自動スクロール判定。過去のメッセージを遡って読んで
  // いる最中に相手のメッセージが届いても、読んでいる位置から引き戻さない。
  // 初回表示・自分の送信・すでに最下部付近を見ている場合だけ最下部へ送る。
  void _autoScrollOnNewMessage(List<ChatMessage> messages) {
    final latest = messages.last;
    if (latest.id == _lastSeenMessageId) return;
    final isFirst = _lastSeenMessageId == null;
    _lastSeenMessageId = latest.id;
    final nearBottom = !_scrollCtrl.hasClients ||
        _scrollCtrl.position.maxScrollExtent - _scrollCtrl.position.pixels < 120;
    if (isFirst || latest.senderId == _myUid || nearBottom) _scrollToBottom();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.navy,
      appBar: AppBar(
        title: Row(children: [
          Container(
            width: 32, height: 32,
            decoration: BoxDecoration(
              gradient: LinearGradient(colors: [AppColors.pinkAccent, appAccent(context)]),
              shape: BoxShape.circle,
            ),
            child: Center(child: Text(
              (_partnerName != null && _partnerName!.isNotEmpty) ? _partnerName!.substring(0, 1) : '2',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Colors.white),
            )),
          ),
          const SizedBox(width: 10),
          Text(_partnerName ?? 'パートナー', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        ]),
      ),
      body: Column(
        children: [
          _buildPinnedBanner(),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => FocusScope.of(context).unfocus(),
              child: StreamBuilder<DateTime?>(
                stream: _partnerReadStream ?? const Stream<DateTime?>.empty(),
                builder: (context, readSnap) {
                  final partnerLastReadAt = readSnap.data;
                  return StreamBuilder<List<ChatMessage>>(
                    stream: _messagesStream,
                    builder: (context, snap) {
                      if (snap.hasError) {
                        return const Center(
                          child: Text('読み込みに失敗しました\nしばらくしてから開き直してください',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.6)),
                        );
                      }
                      final messages = snap.data ?? [];
                      if (!snap.hasData) {
                        return Center(child: CircularProgressIndicator(color: appAccent(context)));
                      }
                      if (messages.isEmpty) {
                        return const Center(
                          child: Text('まだメッセージがありません\n最初のひとことを送ってみましょう',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.6)),
                        );
                      }
                      _messages = messages;
                      _messageKeys.removeWhere((id, _) => !messages.any((m) => m.id == id));
                      _autoScrollOnNewMessage(messages);
                      final lastMyIndex = messages.lastIndexWhere((m) => m.senderId == _myUid);
                      return ListView.builder(
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.all(16),
                        itemCount: messages.length,
                        itemBuilder: (ctx, i) {
                          final message = messages[i];
                          final showDivider = shouldShowDateDivider(
                            i == 0 ? null : messages[i - 1].timestamp,
                            message.timestamp,
                          );
                          final showRead = i == lastMyIndex &&
                              isReadByPartner(message.timestamp, partnerLastReadAt);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (showDivider) _buildDateDivider(message.timestamp),
                              KeyedSubtree(
                                key: _messageKeys.putIfAbsent(message.id, GlobalKey.new),
                                child: _buildBubble(message, showRead: showRead),
                              ),
                            ],
                          );
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
            decoration: const BoxDecoration(
              color: AppColors.navyCard,
              border: Border(top: BorderSide(color: AppColors.hairline)),
            ),
            child: Row(children: [
              CircularActionButton(
                onTap: _sendingImage ? null : _sendImage,
                semanticLabel: '画像を送信',
                size: 36,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                decoration: BoxDecoration(color: AppColors.navySurface, borderRadius: BorderRadius.circular(18)),
                icon: _sendingImage
                    ? Padding(padding: const EdgeInsets.all(9), child: CircularProgressIndicator(strokeWidth: 2, color: appAccentSoft(context)))
                    : const Icon(Icons.camera_alt_outlined, size: 16, color: AppColors.textSecond),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _controller,
                  maxLength: ChatScreen.messageMaxLength,
                  style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
                  decoration: const InputDecoration(
                    hintText: 'メッセージを入力...',
                    counterText: '',
                    contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  ),
                  onSubmitted: (_) => _send(),
                ),
              ),
              const SizedBox(width: 8),
              CircularActionButton(
                onTap: _send,
                semanticLabel: '送信',
                decoration: BoxDecoration(color: appAccent(context), shape: BoxShape.circle),
                icon: const Icon(Icons.arrow_upward, color: Colors.white, size: 18),
              ),
            ]),
          ),
        ],
      ),
    );
  }

  // 日付を跨いだところに出すセンターラインの区切り（#68）。
  // LINEなどのトーク画面と同じく、その日最初のメッセージの上に表示する。
  Widget _buildDateDivider(DateTime date) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 12),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: AppColors.navySurface,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            DateFormat('M月d日（E）', 'ja').format(date),
            style: const TextStyle(
              fontSize: 11.5, color: AppColors.textMuted, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }

  Widget _buildBubble(ChatMessage m, {bool showRead = false}) {
    final isMe = m.senderId == _myUid;
    final timeStr = DateFormat('HH:mm').format(m.timestamp);

    Widget content;
    if (m.imageUrl != null) {
      content = Stack(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(16).copyWith(
              bottomLeft: isMe ? null : const Radius.circular(4),
              bottomRight: isMe ? const Radius.circular(4) : null,
            ),
            // 画像だけのバブルはスクリーンリーダーに何も読まれないため、
            // 「拡大できる」ことをラベルで伝える（アルバムのタイルと同じ文言）。
            child: Semantics(
              button: true,
              label: '写真を開く',
              onTap: () => _openImageDetail(m.imageUrl!),
              onLongPress: () => _showReactionPicker(m),
              child: GestureDetector(
                onTap: () => _openImageDetail(m.imageUrl!),
                onLongPress: () => _showReactionPicker(m),
                child: CachedNetworkImage(
                  imageUrl: m.imageUrl!, width: 180, fit: BoxFit.cover,
                  memCacheWidth: 360, // 表示サイズに対して過大な解像度でデコードしない
                  placeholder: (_, __) => Container(width: 180, height: 140, color: AppColors.navySurface),
                  errorWidget: (_, __, ___) => const ImageLoadError(width: 180),
                ),
              ),
            ),
          ),
          Positioned(
            right: 0, bottom: 0,
            // 見た目の円は小さいままタップ領域だけ44pxに広げ、読み上げラベルも付ける。
            child: Tooltip(
              message: '画像を端末に保存',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _saveImageToDevice(m.imageUrl!),
                child: SizedBox(
                  width: 44, height: 44,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.download_rounded, size: 14, color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    } else {
      content = GestureDetector(
        onLongPress: () => _showReactionPicker(m),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: isMe ? appAccent(context) : AppColors.navySurface,
            borderRadius: BorderRadius.circular(18).copyWith(
              bottomLeft: isMe ? null : const Radius.circular(4),
              bottomRight: isMe ? const Radius.circular(4) : null,
            ),
            border: isMe ? null : Border.all(color: AppColors.hairline),
          ),
          child: Text(m.text, style: TextStyle(
            fontSize: 13, color: isMe ? Colors.white : AppColors.textPrimary, height: 1.5,
          )),
        ),
      );
    }

    final bubble = Padding(
      padding: EdgeInsets.only(bottom: 4, left: isMe ? 48 : 0, right: isMe ? 0 : 48),
      child: Column(
        crossAxisAlignment: isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          content,
          if (m.reactions.isNotEmpty) _buildReactionsRow(m),
          Padding(
            padding: const EdgeInsets.only(top: 3, left: 4, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (m.isPinned) ...[
                  Semantics(
                    label: 'ピン留め中',
                    child: Icon(Icons.push_pin, size: 10, color: appAccentSoft(context)),
                  ),
                  const SizedBox(width: 3),
                ],
                if (showRead) ...[
                  Text('既読', style: TextStyle(fontSize: 9.5, color: appAccentSoft(context))),
                  const SizedBox(width: 4),
                ],
                Text(timeStr, style: const TextStyle(fontSize: 9.5, color: AppColors.textMuted)),
              ],
            ),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );

    // ピン留めから飛んできたメッセージは、少しの間だけ背景を付けて見つけやすくする。
    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      decoration: BoxDecoration(
        color: _highlightedId == m.id
            ? appAccent(context).withValues(alpha: 0.12)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
      ),
      child: bubble,
    );
  }

  // 絵文字ごとの人数をまとめて小さなピルで表示する。タップで自分の
  // リアクションをその場でトグルできる（外す/この絵文字に切り替える）。
  Widget _buildReactionsRow(ChatMessage m) {
    final counts = <String, int>{};
    for (final emoji in m.reactions.values) {
      counts[emoji] = (counts[emoji] ?? 0) + 1;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 4,
        children: counts.entries.map((e) {
          final mine = m.reactions[_myUid] == e.key;
          return Semantics(
            button: true,
            selected: mine,
            label: '${e.key} ${e.value}人がリアクション',
            hint: mine ? 'タップで自分のリアクションを外す' : 'タップで同じリアクションを付ける',
            excludeSemantics: true,
            child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _toggleReaction(m, e.key),
            child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32),
            child: Center(
            widthFactor: 1,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: mine
                    ? appAccent(context).withValues(alpha: 0.2)
                    : AppColors.navySurface,
                borderRadius: BorderRadius.circular(12),
                border: mine ? Border.all(color: appAccent(context)) : null,
              ),
              child: Text('${e.key} ${e.value}', style: const TextStyle(fontSize: 11)),
            ),
            ),
            ),
            ),
          );
        }).toList(),
      ),
    );
  }
}
