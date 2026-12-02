import 'package:flutter/material.dart';
import '../models/models.dart';
import '../services/shopping_list_service.dart';
import '../utils/app_theme.dart';
import '../widgets/load_error_view.dart';
import '../widgets/circular_action_button.dart';
import '../widgets/confirm_delete_dialog.dart';

// ── 買い物リスト ──────────────────────────────────────
// 市場調査（2026年8月、propose-feature）で夫婦・カップル向けアプリの
// 人気機能として挙がっていた「買い物リスト」。TimeTreeにはこの概念自体が
// 無い差別化要素。todos（やりたいことリスト）とは別に、
// 日用品・食材の買い出しを2人で共有する。
class ShoppingListScreen extends StatefulWidget {
  /// 品名・数量の入力文字数の上限。
  static const titleMaxLength = 100;
  static const quantityMaxLength = 20;

  final String coupleId;
  // テストからエラー/データを直接流し込むための注入ポイント。
  // 未指定時は本番のFirestoreストリームを使う。
  final Stream<List<ShoppingItem>>? itemsStreamOverride;
  // テストからfake_cloud_firestore等を差し込むための注入ポイント。
  final ShoppingListService? shoppingListServiceOverride;

  const ShoppingListScreen({
    super.key,
    required this.coupleId,
    this.itemsStreamOverride,
    this.shoppingListServiceOverride,
  });

  @override
  State<ShoppingListScreen> createState() => _ShoppingListScreenState();
}

class _ShoppingListScreenState extends State<ShoppingListScreen> {
  // ShoppingListService() は生成時にFirebaseFirestore.instanceへ即座に触れる
  // ため、itemsStreamOverrideを使うテストではFirebase初期化なしに動けるよう
  // 実際に使うときまで生成を遅らせる。
  ShoppingListService? _serviceInstance;
  ShoppingListService get _service =>
      _serviceInstance ??= widget.shoppingListServiceOverride ?? ShoppingListService();
  final _titleController = TextEditingController();
  final _quantityController = TextEditingController();

  late Stream<List<ShoppingItem>> _itemsStream = _buildItemsStream();

  Stream<List<ShoppingItem>> _buildItemsStream() =>
      widget.itemsStreamOverride ?? _service.watchItems(widget.coupleId);

  // 一時的な通信エラーで止まったストリームを張り直す（エラー表示の「再読み込み」）。
  int _loadAttempt = 0;
  void _retryLoad() => setState(() {
    _itemsStream = _buildItemsStream();
    _loadAttempt++; // 同じStreamが返っても購読し直させる
  });

  @override
  void dispose() {
    _titleController.dispose();
    _quantityController.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) return;
    final quantity = _quantityController.text.trim();
    _titleController.clear();
    _quantityController.clear();
    try {
      await _service.addItem(widget.coupleId, title, quantity: quantity.isEmpty ? null : quantity);
    } catch (e) {
      _titleController.text = title;
      _quantityController.text = quantity;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('追加に失敗しました。もう一度お試しください')),
        );
      }
    }
  }

  Future<void> _setDone(ShoppingItem item, bool done) async {
    try {
      await _service.setDone(item, done);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('更新に失敗しました。もう一度お試しください')),
        );
      }
    }
  }

  Future<void> _delete(ShoppingItem item) async {
    try {
      await _service.deleteItem(item);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('削除に失敗しました。もう一度お試しください')),
        );
      }
    }
  }

  // ゴミ箱を持たないコレクションのため、元に戻せない削除は必ず確認を挟む。
  Future<void> _confirmAndDelete(ShoppingItem item) async {
    final confirmed = await confirmDelete(
      context,
      title: '買い物リストから削除',
      message: '「${item.title}」を削除します。元に戻せません。',
    );
    if (!confirmed) return;
    await _delete(item);
  }

  // 直近のストリームで見えている購入済みの件数。一括削除の確認文言と、
  // 対象が無いときの案内に使う（setStateは不要なので代入のみ）。
  int _doneCount = 0;

  // 一括削除は複数件が一度に消え、ゴミ箱も無いので、個別削除と同じく確認を挟む。
  // 以前は確認なし・失敗しても無反応で、押し間違えると戻せず、
  // 通信エラーのときは例外が拾われないままだった。
  Future<void> _clearDone() async {
    if (_doneCount == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('購入済みのものはありません')),
      );
      return;
    }
    final confirmed = await confirmDelete(
      context,
      title: '購入済みをまとめて削除',
      message: '購入済みの$_doneCount件を削除します。元に戻せません。',
    );
    if (!confirmed) return;
    try {
      await _service.clearDone(widget.coupleId);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('削除に失敗しました。もう一度お試しください')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.navy,
      appBar: AppBar(
        title: const Text('買い物リスト'),
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            tooltip: '購入済みをまとめて削除',
            onPressed: _clearDone,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: StreamBuilder<List<ShoppingItem>>(
              key: ValueKey(_loadAttempt),
              stream: _itemsStream,
              builder: (context, snap) {
                // hasDataだけを見ていると、権限エラー等でストリームがエラーに
                // 落ちたときに無限ローディングのまま固まる。
                if (snap.hasError) {
                  return LoadErrorView(onRetry: _retryLoad);
                }
                if (!snap.hasData) {
                  return Center(child: CircularProgressIndicator(color: appAccent(context)));
                }
                final items = snap.data!;
                _doneCount = items.where((i) => i.done).length;
                if (items.isEmpty) {
                  return const Center(
                    child: Text('まだ買い物リストは空です\n買うものを書いておきましょう',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.6)),
                  );
                }
                return ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: items.length,
                  itemBuilder: (ctx, i) => _buildTile(items[i]),
                );
              },
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
            decoration: const BoxDecoration(
              color: AppColors.navyCard,
              border: Border(top: BorderSide(color: AppColors.hairline)),
            ),
            child: Row(children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _titleController,
                  maxLength: ShoppingListScreen.titleMaxLength,
                  style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
                  decoration: const InputDecoration(
                    hintText: '買うもの...',
                    counterText: '',
                    contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  ),
                  onSubmitted: (_) => _add(),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: TextField(
                  controller: _quantityController,
                  maxLength: ShoppingListScreen.quantityMaxLength,
                  style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
                  decoration: const InputDecoration(
                    hintText: '数量',
                    counterText: '',
                    contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  ),
                  onSubmitted: (_) => _add(),
                ),
              ),
              const SizedBox(width: 8),
              CircularActionButton(
                onTap: _add,
                semanticLabel: '買い物リストに追加',
                decoration: BoxDecoration(color: appAccent(context), shape: BoxShape.circle),
                icon: const Icon(Icons.add, color: Colors.white, size: 20),
              ),
            ]),
          ),
        ],
      ),
    );
  }

  Widget _buildTile(ShoppingItem item) {
    return Dismissible(
      key: ValueKey(item.id),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          color: Colors.redAccent.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(16),
        ),
        child: const Icon(Icons.delete_outline, color: Colors.redAccent),
      ),
      confirmDismiss: (_) => confirmDelete(
        context,
        title: '買い物リストから削除',
        message: '「${item.title}」を削除します。元に戻せません。',
      ),
      onDismissed: (_) => _delete(item),
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.hairline),
        ),
        // CheckboxListTile（ListTile系）はMaterial祖先の上でないと
        // タップ時のインクスプラッシュが描画されない（背景色に隠れて見えなく
        // なるとFlutterが警告する）ため、背景色はここではなくMaterialに持たせる。
        child: Material(
          color: AppColors.navySurface,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Row(
              children: [
                Checkbox(
                  value: item.done,
                  onChanged: (v) => _setDone(item, v ?? false),
                  activeColor: appAccent(context),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.title,
                          style: TextStyle(
                            fontSize: 14,
                            color: item.done ? AppColors.textMuted : AppColors.textPrimary,
                            decoration: item.done ? TextDecoration.lineThrough : null,
                          ),
                        ),
                        if (item.quantity != null && item.quantity!.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: appAccent(context).withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              item.quantity!,
                              style: TextStyle(fontSize: 10.5, color: appAccent(context)),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20, color: AppColors.textMuted),
                  tooltip: '「${item.title}」を削除',
                  onPressed: () => _confirmAndDelete(item),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
