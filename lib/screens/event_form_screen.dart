import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import '../models/models.dart';
import '../services/event_service.dart';
import '../services/storage_service.dart';
import '../services/google_calendar_service.dart';
import '../services/settings_service.dart';
import '../utils/app_theme.dart';
import '../widgets/event_datetime_fields.dart';
import '../widgets/image_load_error.dart';
import '../widgets/section_label.dart';
import '../widgets/thumb_remove_button.dart';

// ── 予定の新規作成・編集フォーム（共用）───────────────
class EventFormScreen extends StatefulWidget {
  /// 入力欄の文字数上限。巨大な文字列がカレンダー表示や通知本文を壊すのを防ぐ。
  static const titleMaxLength = 100;
  static const locationMaxLength = 100;
  static const memoMaxLength = 1000;

  final String coupleId;
  final AimaruEvent? existing;   // null なら新規作成
  final DateTime? initialDate;
  // やりたいことリストから「カレンダーに登録」した場合など、新規作成時に
  // タイトルだけ引き継ぎたいケース用。existingがある場合はそちらを優先する。
  final String? initialTitle;

  // テストからFirebase/Google APIに触れずに検証するための注入ポイント
  // （bug_report_screen.dartのserviceOverrideと同じ設計）。
  final EventService? eventServiceOverride;
  final StorageService? storageServiceOverride;
  final GoogleCalendarService? calendarServiceOverride;
  final SettingsService? settingsServiceOverride;
  // 写真選択（権限拒否などで例外になり得る）を差し替えるテスト用の注入ポイント。
  final Future<List<XFile>> Function()? pickImagesOverride;
  final List<File>? initialImagesForTest;

  const EventFormScreen({
    super.key,
    required this.coupleId,
    this.existing,
    this.initialDate,
    this.initialTitle,
    this.eventServiceOverride,
    this.storageServiceOverride,
    this.calendarServiceOverride,
    this.settingsServiceOverride,
    this.pickImagesOverride,
    this.initialImagesForTest,
  });

  @override
  State<EventFormScreen> createState() => _EventFormScreenState();
}

class _EventFormScreenState extends State<EventFormScreen> {
  // serviceOverrideを使うテストではFirebase初期化なしに動けるよう、
  // 未使用の場合のみ生成する（bug_report_screen.dartと同じ遅延getterパターン）。
  EventService?          _eventServiceInstance;
  StorageService?        _storageServiceInstance;
  GoogleCalendarService? _calendarServiceInstance;
  final _picker = ImagePicker();

  EventService get _eventService =>
      widget.eventServiceOverride ?? (_eventServiceInstance ??= EventService());
  StorageService get _storageService =>
      widget.storageServiceOverride ?? (_storageServiceInstance ??= StorageService());
  GoogleCalendarService get _calendarService =>
      widget.calendarServiceOverride ?? (_calendarServiceInstance ??= GoogleCalendarService());

  late final _titleCtrl    =
      TextEditingController(text: widget.existing?.title ?? widget.initialTitle ?? '');
  late final _locationCtrl = TextEditingController(text: widget.existing?.location ?? '');
  late final _memoCtrl     = TextEditingController(text: widget.existing?.memo ?? '');

  late DateTime  _date       = widget.existing?.date ?? widget.initialDate ?? DateTime.now();
  late DateTime  _endDate    = widget.existing?.endDate ??
      (widget.existing?.date ?? widget.initialDate ?? DateTime.now()).add(const Duration(hours: 1));
  late EventType _type       = widget.existing?.type ?? EventType.date;
  late bool      _recurring  = widget.existing?.recurring ?? false;
  late bool      _allDay     = widget.existing?.allDay ?? false;
  late EventVisibility _visibility = widget.existing?.visibility ?? EventVisibility.shared;
  bool _syncGoogle = false;
  late final List<String> _existingImages = List.from(widget.existing?.imageUrls ?? []);

  late final List<File> _newImages = List.from(widget.initialImagesForTest ?? const []);
  bool _saving = false;

  bool get _isEdit => widget.existing != null;

  // 入力途中で戻る操作を確認するため、開いた時点の値を覚えておく。
  late final String _initialTitle    = _titleCtrl.text;
  late final DateTime _initialDate   = _date;
  late final DateTime _initialEnd    = _endDate;
  late final EventType _initialType  = _type;
  late final bool _initialRecurring  = _recurring;
  late final bool _initialAllDay     = _allDay;
  late final EventVisibility _initialVisibility = _visibility;
  late final int _initialNewImageCount = _newImages.length;
  late final int _initialExistingImageCount = _existingImages.length;

  // Googleカレンダー同期は既定値が非同期で入るため、変更扱いにしない。
  bool get _isDirty =>
      _titleCtrl.text != _initialTitle ||
      _locationCtrl.text != (widget.existing?.location ?? '') ||
      _memoCtrl.text != (widget.existing?.memo ?? '') ||
      _date != _initialDate ||
      _endDate != _initialEnd ||
      _type != _initialType ||
      _recurring != _initialRecurring ||
      _allDay != _initialAllDay ||
      _visibility != _initialVisibility ||
      _newImages.length != _initialNewImageCount ||
      _existingImages.length != _initialExistingImageCount;

  Future<void> _confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('入力を破棄しますか？'),
        content: const Text('保存していない変更は失われます。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('編集を続ける')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('破棄する')),
        ],
      ),
    );
    if (discard == true && mounted) Navigator.of(context).pop();
  }

  @override
  void initState() {
    super.initState();
    // late final は最初のアクセス時に評価されるため、入力が始まる前に開いた時点の値を確定させる。
    _initialTitle; _initialDate; _initialEnd; _initialType; _initialRecurring;
    _initialAllDay; _initialVisibility; _initialNewImageCount; _initialExistingImageCount;
    if (widget.existing != null) {
      _syncGoogle = widget.existing!.googleCalendarEventId != null;
    } else {
      // 新規作成時は設定画面のデフォルト値を反映
      _loadDefaultSync();
    }
  }

  // 端末設定の読み出しが失敗しても、握らないと結果を待たない呼び出しなので
  // 拾い手のない非同期例外になる。既定値（同期しない）のままフォームを使えるようにする。
  Future<void> _loadDefaultSync() async {
    try {
      final value = await (widget.settingsServiceOverride ?? SettingsService())
          .getDefaultSyncGoogleCalendar();
      if (mounted) setState(() => _syncGoogle = value);
    } catch (e) {
      debugPrint('[Googleカレンダー同期の既定値の取得に失敗] $e');
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _locationCtrl.dispose();
    _memoCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickImages() async {
    final List<XFile> files;
    try {
      files = await (widget.pickImagesOverride?.call() ?? _picker.pickMultiImage());
    } catch (e) {
      // 写真へのアクセス拒否などで選択自体が失敗しても拾い手のない例外にしない。
      debugPrint('pick event images failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('写真を選べませんでした。写真へのアクセス許可を確認してもう一度お試しください')));
      }
      return;
    }
    if (!mounted) return;
    if (files.isNotEmpty) {
      setState(() => _newImages.addAll(files.map((f) => File(f.path))));
    }
  }

  Future<void> _save() async {
    if (_titleCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('タイトルを入力してください')),
      );
      return;
    }
    setState(() => _saving = true);

    try {
      final location = _locationCtrl.text.trim().isEmpty ? null : _locationCtrl.text.trim();
      final memo     = _memoCtrl.text.trim().isEmpty ? null : _memoCtrl.text.trim();

      AimaruEvent event;
      if (_isEdit) {
        final e = widget.existing!;
        event = AimaruEvent(
          id: e.id, coupleId: e.coupleId,
          title: _titleCtrl.text.trim(), date: _date, endDate: _endDate,
          type: _type, location: location, memo: memo,
          imageUrls: _existingImages, createdBy: e.createdBy,
          recurring: _recurring, allDay: _allDay,
          googleCalendarEventId: e.googleCalendarEventId,
          visibility: _visibility,
        );
        await _eventService.updateEvent(event);
      } else {
        event = await _eventService.addEvent(widget.coupleId, AimaruEvent(
          id: '', coupleId: widget.coupleId,
          title: _titleCtrl.text.trim(), date: _date, endDate: _endDate,
          type: _type, location: location, memo: memo,
          createdBy: '', recurring: _recurring, allDay: _allDay,
          visibility: _visibility,
        ));
      }

      // 新しい画像をアップロードして紐付け
      if (_newImages.isNotEmpty) {
        final uploaded = await Future.wait(
          _newImages.map((f) => _storageService.uploadEventImage(widget.coupleId, event.id, f)),
        );
        event = event.copyWith(imageUrls: [..._existingImages, ...uploaded]);
        await _eventService.updateEvent(event);
      }

      // Googleカレンダー同期
      if (_syncGoogle) {
        final gId = await _calendarService.pushEvent(event);
        if (gId != null) {
          await _eventService.updateEvent(event.copyWith(googleCalendarEventId: gId));
        }
      } else if (event.googleCalendarEventId != null) {
        // 同期をOFFにした場合はGoogle側からも削除
        await _calendarService.deleteEvent(event.googleCalendarEventId!);
      }

      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('保存に失敗しました。もう一度お試しください')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 入力途中（未保存）で戻る操作をしたときだけ、破棄の確認を挟む。
      // テキスト入力ではbuildが走らないため、canPopは固定でfalseにして都度判定する。
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_saving || !_isDirty) {
          Navigator.of(context).pop();
        } else {
          _confirmDiscard();
        }
      },
      child: Scaffold(
      backgroundColor: AppColors.navy,
      appBar: AppBar(
        title: Text(_isEdit ? '予定を編集' : '新しい予定'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: _saving
                ? SizedBox(
                    width: 16, height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: appAccent(context)),
                  )
                : Text('保存', style: TextStyle(color: appAccentSoft(context), fontWeight: FontWeight.w600)),
          ),
        ],
      ),
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => FocusScope.of(context).unfocus(),
        child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _titleCtrl,
            maxLength: EventFormScreen.titleMaxLength,
            style: const TextStyle(fontSize: 16, color: AppColors.textPrimary),
            decoration: const InputDecoration(hintText: 'タイトル（例: 水族館デート）', counterText: ''),
          ),
          const SizedBox(height: 16),

          const SectionLabel('種類'),
          Wrap(
            spacing: 8,
            children: EventType.values.map((t) => ChoiceChip(
              label: Text('${t.emoji} ${t.label}'),
              selected: _type == t,
              onSelected: (_) => setState(() => _type = t),
              selectedColor: appAccent(context),
              backgroundColor: AppColors.navySurface,
              labelStyle: TextStyle(
                fontSize: 12,
                color: _type == t ? Colors.white : AppColors.textSecond,
              ),
              side: const BorderSide(color: AppColors.hairline),
            )).toList(),
          ),
          const SizedBox(height: 16),

          const SectionLabel('日時'),
          EventDateTimeFields(
            start: _date,
            end: _endDate,
            allDay: _allDay,
            onStartChanged: (v) => setState(() => _date = v),
            onEndChanged: (v) => setState(() => _endDate = v),
            onAllDayChanged: (v) => setState(() => _allDay = v),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('毎年繰り返す', style: TextStyle(fontSize: 13, color: AppColors.textSecond)),
              Switch(
                value: _recurring,
                onChanged: (v) => setState(() => _recurring = v),
                activeThumbColor: appAccent(context),
              ),
            ],
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Expanded(
                child: Text('自分だけに表示（相手には見えません）',
                    style: TextStyle(fontSize: 13, color: AppColors.textSecond)),
              ),
              Switch(
                value: _visibility == EventVisibility.private,
                onChanged: (v) => setState(
                  () => _visibility = v ? EventVisibility.private : EventVisibility.shared,
                ),
                activeThumbColor: appAccent(context),
              ),
            ],
          ),
          const SizedBox(height: 8),

          const SectionLabel('場所（任意）'),
          TextField(
            controller: _locationCtrl,
            maxLength: EventFormScreen.locationMaxLength,
            style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
            decoration: const InputDecoration(hintText: '例: 新江ノ島水族館', counterText: ''),
          ),
          const SizedBox(height: 16),

          const SectionLabel('メモ（任意）'),
          TextField(
            controller: _memoCtrl,
            maxLines: 3,
            maxLength: EventFormScreen.memoMaxLength,
            style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
            decoration: const InputDecoration(hintText: 'メモを書く...'),
          ),
          const SizedBox(height: 16),

          const SectionLabel('写真'),
          Wrap(
            spacing: 8, runSpacing: 8,
            children: [
              ..._existingImages.map((url) => _ImageThumb.network(
                url,
                onRemove: () => setState(() => _existingImages.remove(url)),
              )),
              ..._newImages.map((file) => _ImageThumb.file(
                file,
                onRemove: () => setState(() => _newImages.remove(file)),
              )),
              // アイコンだけのボタンはスクリーンリーダーに何も読まれないため、ラベルを付ける
              // （アルバム画面の追加ボタンのtooltipと同じ文言）。
              Semantics(
                button: true,
                label: '写真を追加',
                excludeSemantics: true,
                onTap: _pickImages,
                child: GestureDetector(
                  onTap: _pickImages,
                  child: Container(
                    width: 72, height: 72,
                    decoration: BoxDecoration(
                      color: AppColors.navySurface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppColors.hairline),
                    ),
                    child: const Icon(Icons.add_photo_alternate_outlined, color: AppColors.textMuted),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),

          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.navySurface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.hairline),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('Googleカレンダーに同期', style: TextStyle(fontSize: 13, color: AppColors.textPrimary)),
                Switch(
                  value: _syncGoogle,
                  onChanged: (v) => setState(() => _syncGoogle = v),
                  activeThumbColor: appAccent(context),
                ),
              ],
            ),
          ),
          const SizedBox(height: 32),
        ],
        ),
      ),
    ));
  }
}

class _ImageThumb extends StatelessWidget {
  final String? url;
  final File? file;
  final VoidCallback onRemove;

  const _ImageThumb.network(String this.url, {required this.onRemove}) : file = null;
  const _ImageThumb.file(File this.file, {required this.onRemove}) : url = null;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: url != null
            ? Image.network(
                url!, width: 72, height: 72, fit: BoxFit.cover,
                // 読み込めないとサムネが空白になり、写真が付いているのか分からない
                errorBuilder: (_, __, ___) => const ImageLoadError(width: 72, height: 72),
              )
            : Image.file(file!, width: 72, height: 72, fit: BoxFit.cover),
      ),
      Positioned(
        top: 0, right: 0,
        child: ThumbRemoveButton(onTap: onRemove),
      ),
    ],
  );
}
