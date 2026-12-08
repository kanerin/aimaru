import 'package:flutter/material.dart';
import '../models/models.dart';
import 'event_form_screen.dart';
import '../services/google_calendar_service.dart';
import '../services/google_calendar_cache_service.dart';
import '../utils/app_theme.dart';
import '../widgets/event_datetime_fields.dart';
import '../widgets/section_label.dart';

// ── Googleカレンダー由来の自分の予定を編集する画面 ──
// AimaruEventではなく、Google Calendar上の実データ(GCalEventSummary)を直接編集する。
class GoogleEventEditScreen extends StatefulWidget {
  final String coupleId;
  final GCalEventSummary event;

  // テストからGoogle/Firestoreへ触れずに保存・削除の失敗経路を確かめるための注入口
  final GoogleCalendarService? calendarServiceOverride;
  final GoogleCalendarCacheService? cacheServiceOverride;

  const GoogleEventEditScreen({
    super.key,
    required this.coupleId,
    required this.event,
    this.calendarServiceOverride,
    this.cacheServiceOverride,
  });

  @override
  State<GoogleEventEditScreen> createState() => _GoogleEventEditScreenState();
}

class _GoogleEventEditScreenState extends State<GoogleEventEditScreen> {
  late final GoogleCalendarService _calendarService =
      widget.calendarServiceOverride ?? GoogleCalendarService();
  late final GoogleCalendarCacheService _cacheService =
      widget.cacheServiceOverride ?? GoogleCalendarCacheService();

  late final _titleCtrl    = TextEditingController(text: widget.event.title);
  late final _locationCtrl = TextEditingController(text: widget.event.location ?? '');
  late final _memoCtrl     = TextEditingController(text: widget.event.memo ?? '');
  late DateTime _start = widget.event.start;
  // 終日予定の end は「翌日」を指す排他的な値で届くので、表示上は最終日へ戻す
  late final DateTime _initialEnd = widget.event.allDay
      ? _exclusiveEndToLastDay(widget.event.start, widget.event.end)
      : widget.event.end;
  late DateTime _end = _initialEnd;
  late bool _allDay = widget.event.allDay;
  // widget.eventはgoogleCalendarCacheから読んだ直近の同期結果なので、
  // 自分が最後に指定したvisibilityが既に乗っている
  // （GoogleCalendarCacheService.pushMyEventsが同期のたびに付与する）。
  late EventVisibility _visibility = widget.event.visibility;
  bool _saving   = false;
  bool _deleting = false;

  bool get _busy => _saving || _deleting;

  static DateTime _exclusiveEndToLastDay(DateTime start, DateTime end) {
    final last = end.subtract(const Duration(days: 1));
    return last.isBefore(start) ? start : last;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _locationCtrl.dispose();
    _memoCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_titleCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('タイトルを入力してください')),
      );
      return;
    }
    setState(() => _saving = true);

    // 日時を触っていないなら送らない。送り直すと終日/時刻指定を取り違えたときに
    // 元の予定を壊してしまうため、変更したときだけ差し替える。
    final dateChanged = !_start.isAtSameMomentAs(widget.event.start) ||
        !_end.isAtSameMomentAs(_initialEnd) ||
        _allDay != widget.event.allDay;

    final result = await _calendarService.updateGoogleEvent(
      eventId: widget.event.id,
      title: _titleCtrl.text.trim(),
      start: dateChanged ? _start : null,
      end: dateChanged ? _end : null,
      allDay: _allDay,
      location: _locationCtrl.text.trim(),
      memo: _memoCtrl.text.trim(),
    );

    if (!result.ok) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('更新できませんでした: ${result.error}')),
        );
      }
      return;
    }

    // ここまででGoogleカレンダー本体の更新は成功している。以降のふたりのカレンダー
    // 用キャッシュへの反映が失敗しても、例外を拾わないと保存ボタンが回り続けたまま
    // 画面が閉じなくなり、再度保存すると二重に更新してしまう。
    final syncOk = await _syncCacheSafely(() async {
      // Googleカレンダー自体にはvisibilityの概念が無いので、AIMARU側の
      // 台帳（googleEventVisibility）へ別途保存する。_resyncCacheが
      // Google側から予定を取り直したときに、この値をキャッシュへ上書きする。
      await _cacheService.setEventPrivate(
        widget.coupleId,
        widget.event.id,
        _visibility == EventVisibility.private,
      );
      await _resyncCache(_start);
    });

    _closeWithResult(syncOk, 'Googleカレンダーには保存しました。ふたりのカレンダーへの反映は少し遅れる場合があります');
  }

  Future<bool> _syncCacheSafely(Future<void> Function() action) async {
    try {
      await action();
      return true;
    } catch (_) {
      return false;
    }
  }

  // Google側の変更は済んでいるので、キャッシュ反映に失敗しても画面は閉じ、
  // 閉じた先の画面で理由を伝える（この画面のScaffoldはpopで消えるため、先に取っておく）。
  void _closeWithResult(bool syncOk, String syncFailureMessage) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pop(true);
    if (!syncOk) messenger.showSnackBar(SnackBar(content: Text(syncFailureMessage)));
  }

  // カップル間で共有しているキャッシュにも反映されるよう、周辺期間を再同期
  Future<void> _resyncCache(DateTime around) async {
    final rangeStart = DateTime(around.year, around.month - 1, 1);
    final rangeEnd   = DateTime(around.year, around.month + 2, 0, 23, 59);
    final refreshed  = await _calendarService.fetchEvents(start: rangeStart, end: rangeEnd);
    await _cacheService.pushMyEvents(widget.coupleId, refreshed);
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('この予定を削除しますか？'),
        content: Text(
          '「${widget.event.title}」をGoogleカレンダーから削除します。この操作は取り消せません。',
          style: const TextStyle(color: AppColors.textSecond, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('キャンセル')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('削除する', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _deleting = true);
    try {
      final result = await _calendarService.deleteEvent(widget.event.id);
      if (!result.ok) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('削除できませんでした: ${result.error}')),
          );
        }
        return;
      }
      // 削除は元の日付の周辺を再取得しないとキャッシュに残り続ける
      final syncOk = await _syncCacheSafely(() => _resyncCache(widget.event.start));
      _closeWithResult(syncOk, 'Googleカレンダーからは削除しました。ふたりのカレンダーへの反映は少し遅れる場合があります');
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.navy,
      appBar: AppBar(
        title: const Text('Googleカレンダーの予定を編集'),
        actions: [
          TextButton(
            onPressed: _busy ? null : _save,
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
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF4285F4).withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Row(children: [
              Icon(Icons.event, size: 14, color: Color(0xFF4285F4)),
              SizedBox(width: 6),
              Text('Googleカレンダーの予定', style: TextStyle(fontSize: 11, color: Color(0xFF4285F4))),
            ]),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _titleCtrl,
            maxLength: EventFormScreen.titleMaxLength,
            style: const TextStyle(fontSize: 16, color: AppColors.textPrimary),
            decoration: const InputDecoration(hintText: 'タイトル', counterText: ''),
          ),
          const SizedBox(height: 20),

          const SectionLabel('日時'),
          EventDateTimeFields(
            start: _start,
            end: _end,
            allDay: _allDay,
            onStartChanged: (v) => setState(() => _start = v),
            onEndChanged: (v) => setState(() => _end = v),
            onAllDayChanged: (v) => setState(() => _allDay = v),
          ),
          const SizedBox(height: 20),

          // AIMARUで作った予定と同じ「自分だけに表示」の切り替え。Google
          // カレンダー自体にはこの概念が無いため、AIMARU側だけで管理する
          // （googleEventVisibility、Google側のイベントデータは変更しない）。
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
          const SizedBox(height: 12),

          // 場所・メモはGoogleカレンダー側にも同じ概念（location / description）が
          // あるので、このアプリで作った予定と同じように編集できるようにする。
          // ここが編集できないと「アプリで入れた予定は場所を書けるのに、
          // Googleから入れた予定は書けない」という差分が見えてしまう。
          const SectionLabel('場所（任意）'),
          TextField(
            controller: _locationCtrl,
            maxLength: EventFormScreen.locationMaxLength,
            style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
            decoration: const InputDecoration(hintText: '例: 新江ノ島水族館', counterText: ''),
          ),
          const SizedBox(height: 20),

          const SectionLabel('メモ（任意）'),
          TextField(
            controller: _memoCtrl,
            maxLines: 3,
            maxLength: EventFormScreen.memoMaxLength,
            style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
            decoration: const InputDecoration(hintText: 'メモを書く...', counterText: ''),
          ),

          const SizedBox(height: 28),
          Center(
            child: TextButton(
              onPressed: _busy ? null : _delete,
              child: _deleting
                  ? const SizedBox(width: 16, height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.redAccent))
                  : const Text('この予定を削除', style: TextStyle(color: Colors.redAccent, fontSize: 13)),
            ),
          ),
        ],
        ),
      ),
    );
  }
}
