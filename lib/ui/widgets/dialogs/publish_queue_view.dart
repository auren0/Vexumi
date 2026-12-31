import 'dart:async';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../integrations/platform_integrations_service.dart';
import '../../../integrations/publish_queue.dart';
import '../../../integrations/publish_scheduler.dart';
import '../../../integrations/publish_time_zones.dart';
import '../../../state/settings_provider.dart';
import '../common/compact_switch_tile.dart';

String publishDestinationName(PublishDestination d, bool isRu) => switch (d) {
  PublishDestination.youtubeVideo => 'YouTube',
  PublishDestination.youtubeShorts => 'YouTube Shorts',
  PublishDestination.tiktok => 'TikTok',
  PublishDestination.instagramReels => 'Instagram Reels',
  PublishDestination.localFile => isRu ? 'Локальный MP4' : 'Local MP4',
};

String publishModeName(PublishJobMode mode, bool isRu) => switch (mode) {
  PublishJobMode.platformScheduled =>
    isRu ? 'Отложенная публикация YouTube' : 'YouTube scheduled publish',
  PublishJobMode.localScheduled =>
    isRu ? 'Отправка из Vexumi по расписанию' : 'Send from Vexumi on schedule',
  PublishJobMode.reminder => isRu ? 'Только напоминание' : 'Reminder only',
};

String publishModeHelp(PublishJobMode mode, bool isRu) => switch (mode) {
  PublishJobMode.platformScheduled =>
    isRu
        ? 'Видео загружается сейчас как приватное; YouTube сам сделает его общедоступным в выбранное время, даже если Vexumi закрыт.'
        : 'The video uploads now as private; YouTube makes it public at the chosen time even if Vexumi is closed.',
  PublishJobMode.localScheduled =>
    isRu
        ? 'Vexumi отправит видео в выбранное время, только если приложение открыто и компьютер включён. Иначе задание дождётся следующего запуска.'
        : 'Vexumi sends the video at the chosen time only while the app is open and the computer is on. Otherwise the job waits for the next start.',
  PublishJobMode.reminder =>
    isRu
        ? 'Vexumi ничего не отправляет: в выбранное время появится напоминание опубликовать вручную.'
        : 'Vexumi sends nothing: a reminder to publish by hand appears at the chosen time.',
};

String publishJobStateName(PublishJobState state, bool isRu) => switch (state) {
  PublishJobState.scheduled => isRu ? 'Запланировано' : 'Scheduled',
  PublishJobState.paused => isRu ? 'Приостановлено' : 'Paused',
  PublishJobState.due => isRu ? 'Пора выполнить' : 'Due',
  PublishJobState.running => isRu ? 'Выполняется' : 'Running',
  PublishJobState.cancelRequested => isRu ? 'Отмена запрошена' : 'Cancelling',
  PublishJobState.waitingRetry => isRu ? 'Ожидает повтора' : 'Waiting to retry',
  PublishJobState.needsAttention =>
    isRu ? 'Требует внимания' : 'Needs attention',
  PublishJobState.platformScheduled =>
    isRu ? 'Запланировано на YouTube' : 'Scheduled on YouTube',
  PublishJobState.published => isRu ? 'Опубликовано' : 'Published',
  PublishJobState.deliveredToInbox =>
    isRu ? 'Передано в черновики' : 'Delivered to inbox',
  PublishJobState.manuallyCompleted =>
    isRu ? 'Опубликовано вручную' : 'Published by hand',
  PublishJobState.failed => isRu ? 'Ошибка' : 'Failed',
  PublishJobState.cancelled => isRu ? 'Отменено' : 'Cancelled',
  PublishJobState.skipped => isRu ? 'Пропущено' : 'Skipped',
};

String publishAttentionName(PublishJobAttention value, bool isRu) =>
    switch (value) {
      PublishJobAttention.reconciliation =>
        isRu
            ? 'Нужно проверить статус на платформе'
            : 'Check the status on the platform',
      PublishJobAttention.authorization =>
        isRu ? 'Нужна повторная авторизация' : 'Sign in again',
      PublishJobAttention.validation =>
        isRu ? 'Нужно подтвердить данные' : 'Confirm the details',
      PublishJobAttention.configuration =>
        isRu ? 'Нужна настройка интеграции' : 'Integration setup required',
      PublishJobAttention.fileChanged => isRu ? 'MP4 изменён' : 'MP4 changed',
      PublishJobAttention.fileMissing => isRu ? 'MP4 не найден' : 'MP4 missing',
      PublishJobAttention.insufficientSpace =>
        isRu ? 'Мало места на диске' : 'Low disk space',
      PublishJobAttention.quota =>
        isRu ? 'Исчерпан лимит платформы' : 'Platform limit reached',
      PublishJobAttention.missed =>
        isRu ? 'Время пропущено' : 'Time was missed',
      PublishJobAttention.clockChanged =>
        isRu ? 'Системное время изменилось' : 'System clock changed',
      PublishJobAttention.creatorInfoChanged =>
        isRu
            ? 'Настройки аккаунта TikTok изменились'
            : 'TikTok account settings changed',
      PublishJobAttention.timeZoneChanged =>
        isRu ? 'Правила часового пояса изменились' : 'Time zone rules changed',
    };

String _two(int value) => value.toString().padLeft(2, '0');

String _offsetText(int minutes) {
  final sign = minutes < 0 ? '−' : '+';
  final abs = minutes.abs();
  return 'UTC$sign${_two(abs ~/ 60)}:${_two(abs % 60)}';
}

String _wallText(DateTime wall) =>
    '${wall.year}-${_two(wall.month)}-${_two(wall.day)} ${_two(wall.hour)}:${_two(wall.minute)}';

/// Wall time of [instantUtc] in [zoneId]; UTC when ICU is unavailable.
({DateTime wall, int offsetMinutes}) _localize(
  PublishTimeZones? zones,
  String zoneId,
  DateTime instantUtc,
) {
  if (zones != null && zones.isValid(zoneId)) {
    return zones.localize(zoneId, instantUtc);
  }
  final utc = instantUtc.toUtc();
  return (wall: utc, offsetMinutes: 0);
}

/// Human readable schedule: wall time in the job zone, plus this computer's
/// local time when it differs.
String publishScheduleText(PublishSchedule schedule, bool isRu) {
  final wall = parsePublishWallTime(schedule.wallTime);
  final head = wall == null
      ? schedule.wallTime
      : '${_wallText(wall)} ${schedule.timeZoneId} (${_offsetText(schedule.offsetMinutes)})';
  final local = schedule.instantUtc.toLocal();
  final localWall = DateTime.utc(
    local.year,
    local.month,
    local.day,
    local.hour,
    local.minute,
  );
  if (wall != null &&
      local.timeZoneOffset.inMinutes == schedule.offsetMinutes) {
    return head;
  }
  return '$head · ${isRu ? 'на этом компьютере' : 'on this computer'} ${_wallText(localWall)}';
}

String publishJobTitle(PublishJob job) {
  final title = job.metadataSnapshot['title'];
  if (title is String && title.trim().isNotEmpty) return title.trim();
  final caption =
      job.metadataSnapshot['caption'] ?? job.metadataSnapshot['description'];
  if (caption is String && caption.trim().isNotEmpty) {
    final line = caption.trim().split('\n').first;
    return line.length > 60 ? '${line.substring(0, 60)}…' : line;
  }
  return job.filePath.split(RegExp(r'[\\/]')).last;
}

/// What the user chose in [showPublishScheduleDialog].
class PublishScheduleChoice {
  const PublishScheduleChoice({
    required this.mode,
    required this.schedule,
    required this.missedPolicy,
    this.keepLocalCopy = false,
  });

  final PublishJobMode mode;
  final PublishSchedule schedule;
  final MissedPolicy missedPolicy;
  final bool keepLocalCopy;
}

/// Mode, date, time, IANA zone, DST choice, missed policy and the MP4 copy
/// option. With [existing] only the time and policy can change.
Future<PublishScheduleChoice?> showPublishScheduleDialog(
  BuildContext context, {
  required Set<PublishJobMode> modes,
  PublishJob? existing,
  int? fileSize,
}) => showDialog<PublishScheduleChoice>(
  context: context,
  builder: (context) => PublishScheduleDialog(
    modes: modes,
    existing: existing,
    fileSize: fileSize,
  ),
);

class PublishScheduleDialog extends ConsumerStatefulWidget {
  const PublishScheduleDialog({
    super.key,
    required this.modes,
    this.existing,
    this.fileSize,
  });

  final Set<PublishJobMode> modes;
  final PublishJob? existing;
  final int? fileSize;

  @override
  ConsumerState<PublishScheduleDialog> createState() =>
      _PublishScheduleDialogState();
}

class _PublishScheduleDialogState extends ConsumerState<PublishScheduleDialog> {
  late PublishJobMode _mode;
  late String _zoneId;
  late final TextEditingController _date;
  late final TextEditingController _time;
  late final TextEditingController _zone;
  PublishDstResolution? _dst;
  bool _shiftAccepted = false;
  late MissedPolicy _missed;
  bool _keepCopy = false;
  List<String> _zoneIds = const ['Etc/UTC'];
  PublishTimeZones? _zones;

  bool get _isRu => ref.read(settingsProvider).language == AppLanguage.ru;
  String _tr(String en, String ru) => _isRu ? ru : en;

  @override
  void initState() {
    super.initState();
    _zones = ref.read(publishTimeZonesProvider);
    final existing = widget.existing;
    final modes = PublishJobMode.values.where(widget.modes.contains).toList();
    _mode = existing?.mode ?? modes.first;
    _missed = existing?.missedPolicy ?? const MissedPolicy.ask();
    final zones = _zones;
    if (zones != null) {
      try {
        _zoneIds = zones.zoneIds();
      } on Object {
        _zoneIds = const ['Etc/UTC'];
      }
    }
    _zoneId =
        existing?.schedule.timeZoneId ??
        (zones == null ? 'Etc/UTC' : zones.defaultZoneId);
    if (!_zoneIds.contains(_zoneId)) _zoneIds = [..._zoneIds, _zoneId];
    DateTime wall;
    final stored = existing == null
        ? null
        : parsePublishWallTime(existing.schedule.wallTime);
    if (stored != null) {
      wall = stored;
      if (existing!.schedule.dstResolution != PublishDstResolution.exact) {
        _dst = existing.schedule.dstResolution;
        _shiftAccepted =
            existing.schedule.dstResolution ==
            PublishDstResolution.shiftedForward;
      }
    } else {
      // Next full quarter hour at least one hour ahead, in the chosen zone.
      final now = ref.read(publishClockProvider).nowUtc();
      final next = now.add(const Duration(hours: 1));
      final rounded = DateTime.fromMicrosecondsSinceEpoch(
        (next.microsecondsSinceEpoch ~/ (15 * 60 * 1000000) + 1) *
            15 *
            60 *
            1000000,
        isUtc: true,
      );
      wall = _localize(zones, _zoneId, rounded).wall;
    }
    _date = TextEditingController(
      text: '${wall.year}-${_two(wall.month)}-${_two(wall.day)}',
    );
    _time = TextEditingController(
      text: '${_two(wall.hour)}:${_two(wall.minute)}',
    );
    _zone = TextEditingController(text: _zoneId);
  }

  @override
  void dispose() {
    _date.dispose();
    _time.dispose();
    _zone.dispose();
    super.dispose();
  }

  DateTime? get _wall =>
      parsePublishWallTime('${_date.text.trim()}T${_time.text.trim()}');

  PublishWallTimeResolution? _resolution(DateTime wall) {
    final zones = _zones;
    if (zones == null || !zones.isValid(_zoneId)) return null;
    try {
      return zones.resolve(_zoneId, wall);
    } on Object {
      return null;
    }
  }

  /// The schedule for the current input, or the reason it is not valid yet.
  ({PublishSchedule? schedule, String? issue}) _evaluate() {
    final wall = _wall;
    if (wall == null) {
      return (
        schedule: null,
        issue: _tr(
          'Enter the date as YYYY-MM-DD and the time as HH:MM.',
          'Введите дату как ГГГГ-ММ-ДД и время как ЧЧ:ММ.',
        ),
      );
    }
    final normalized = DateTime.utc(
      wall.year,
      wall.month,
      wall.day,
      wall.hour,
      wall.minute,
    );
    if (normalized.month != wall.month || normalized.day != wall.day) {
      return (
        schedule: null,
        issue: _tr('This date does not exist.', 'Такой даты не существует.'),
      );
    }
    PublishSchedule? schedule;
    final zones = _zones;
    if (zones == null || !zones.isValid(_zoneId)) {
      if (_zoneId != 'Etc/UTC') {
        return (
          schedule: null,
          issue: _tr(
            'Time zone data is unavailable. Use Etc/UTC.',
            'Данные часовых поясов недоступны. Используйте Etc/UTC.',
          ),
        );
      }
      schedule = PublishSchedule(
        instantUtc: wall,
        timeZoneId: 'Etc/UTC',
        wallTime: publishWallTimeText(wall),
        offsetMinutes: 0,
      );
    } else {
      final resolution = _resolution(wall);
      if (resolution == null) {
        return (
          schedule: null,
          issue: _tr('Unknown time zone.', 'Неизвестный часовой пояс.'),
        );
      }
      final choice = switch (resolution.kind) {
        PublishWallTimeKind.exact => PublishDstResolution.exact,
        PublishWallTimeKind.ambiguous =>
          _dst == PublishDstResolution.earlier ||
                  _dst == PublishDstResolution.later
              ? _dst
              : null,
        PublishWallTimeKind.skipped =>
          _shiftAccepted ? PublishDstResolution.shiftedForward : null,
      };
      if (choice == null) {
        return (
          schedule: null,
          issue: resolution.kind == PublishWallTimeKind.ambiguous
              ? _tr(
                  'Choose which of the repeated times to use.',
                  'Выберите, какое из повторяющихся времён использовать.',
                )
              : _tr(
                  'Confirm the shift to the next valid time.',
                  'Подтвердите перенос на ближайшее существующее время.',
                ),
        );
      }
      schedule = publishScheduleFor(zones, _zoneId, wall, choice: choice);
    }
    if (schedule == null) {
      return (
        schedule: null,
        issue: _tr('Choose a valid time.', 'Выберите корректное время.'),
      );
    }
    final now = ref.read(publishClockProvider).nowUtc();
    final lead = _mode == PublishJobMode.platformScheduled
        ? publishPlatformLead
        : const Duration(minutes: 1);
    if (schedule.instantUtc.difference(now) < lead) {
      return (
        schedule: null,
        issue: _mode == PublishJobMode.platformScheduled
            ? _tr(
                'YouTube needs the time at least ${publishPlatformLead.inMinutes} minutes ahead.',
                'YouTube требует время минимум на ${publishPlatformLead.inMinutes} минут позже текущего.',
              )
            : _tr(
                'Choose a time at least one minute ahead.',
                'Выберите время минимум на минуту позже текущего.',
              ),
      );
    }
    return (schedule: schedule, issue: null);
  }

  Future<void> _pickDate() async {
    final wall = _wall;
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: wall == null
          ? now
          : DateTime(wall.year, wall.month, wall.day),
      firstDate: DateTime(
        now.year,
        now.month,
        now.day,
      ).subtract(const Duration(days: 1)),
      lastDate: DateTime(now.year + 2, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _date.text = '${picked.year}-${_two(picked.month)}-${_two(picked.day)}';
      _dst = null;
      _shiftAccepted = false;
    });
  }

  Future<void> _pickTime() async {
    final wall = _wall;
    final picked = await showTimePicker(
      context: context,
      initialTime: wall == null
          ? TimeOfDay.now()
          : TimeOfDay(hour: wall.hour, minute: wall.minute),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _time.text = '${_two(picked.hour)}:${_two(picked.minute)}';
      _dst = null;
      _shiftAccepted = false;
    });
  }

  List<Widget> _dstControls() {
    final wall = _wall;
    if (wall == null) return const [];
    final resolution = _resolution(wall);
    if (resolution == null) return const [];
    switch (resolution.kind) {
      case PublishWallTimeKind.exact:
        return const [];
      case PublishWallTimeKind.ambiguous:
        return [
          Text(
            _tr(
              'This time occurs twice in $_zoneId (clocks go back). Choose one:',
              'Это время повторяется в $_zoneId (перевод часов назад). Выберите:',
            ),
          ),
          RadioGroup<PublishDstResolution>(
            groupValue: _dst,
            onChanged: (value) => setState(() => _dst = value),
            child: Column(
              children: [
                RadioListTile<PublishDstResolution>(
                  dense: true,
                  value: PublishDstResolution.earlier,
                  title: Text(
                    '${_tr('First', 'Первое')} · ${_offsetText(resolution.earlierOffsetMinutes)}',
                  ),
                ),
                RadioListTile<PublishDstResolution>(
                  dense: true,
                  value: PublishDstResolution.later,
                  title: Text(
                    '${_tr('Second', 'Второе')} · ${_offsetText(resolution.laterOffsetMinutes)}',
                  ),
                ),
              ],
            ),
          ),
        ];
      case PublishWallTimeKind.skipped:
        final shifted = _localize(_zones, _zoneId, resolution.earlierUtc).wall;
        return [
          Text(
            _tr(
              'This time does not exist in $_zoneId (clocks go forward).',
              'Этого времени нет в $_zoneId (перевод часов вперёд).',
            ),
          ),
          CheckboxListTile(
            dense: true,
            value: _shiftAccepted,
            onChanged: (value) =>
                setState(() => _shiftAccepted = value == true),
            title: Text(
              _tr(
                'Use the next valid time: ${_wallText(shifted)}',
                'Использовать ближайшее время: ${_wallText(shifted)}',
              ),
            ),
          ),
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(settingsProvider.select((s) => s.language));
    final existing = widget.existing;
    final evaluation = _evaluate();
    final schedule = evaluation.schedule;
    final modes = PublishJobMode.values.where(widget.modes.contains).toList();
    final missedChoices = <MissedPolicy>[
      const MissedPolicy.ask(),
      if (_mode == PublishJobMode.localScheduled) ...const [
        MissedPolicy.runIfWithin(Duration(hours: 1)),
        MissedPolicy.runIfWithin(Duration(hours: 6)),
        MissedPolicy.runIfWithin(Duration(hours: 24)),
      ],
      const MissedPolicy.skip(),
    ];
    if (!missedChoices.contains(_missed)) _missed = const MissedPolicy.ask();
    String missedName(MissedPolicy policy) => switch (policy.kind) {
      MissedPolicyKind.ask => _tr('Ask me', 'Спросить меня'),
      MissedPolicyKind.skip => _tr(
        'Skip the publication',
        'Пропустить публикацию',
      ),
      MissedPolicyKind.runIfWithin => _tr(
        'Send if late by at most ${policy.window.inHours} h, otherwise ask',
        'Отправить при опоздании не более ${policy.window.inHours} ч, иначе спросить',
      ),
    };
    final copyMb = widget.fileSize == null
        ? null
        : (widget.fileSize! / (1 << 20)).ceil();
    return AlertDialog(
      title: Text(
        existing == null
            ? _tr('Schedule publication', 'Запланировать публикацию')
            : _tr('Reschedule', 'Перенести'),
      ),
      scrollable: true,
      content: SizedBox(
        width: 540,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (existing == null) ...[
              Semantics(
                header: true,
                child: Text(
                  _tr('Mode', 'Режим'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              RadioGroup<PublishJobMode>(
                groupValue: _mode,
                onChanged: (value) => setState(() => _mode = value ?? _mode),
                child: Column(
                  children: [
                    for (final mode in modes)
                      RadioListTile<PublishJobMode>(
                        dense: true,
                        value: mode,
                        title: Text(publishModeName(mode, _isRu)),
                        subtitle: Text(publishModeHelp(mode, _isRu)),
                      ),
                  ],
                ),
              ),
            ] else
              Text(
                '${publishModeName(existing.mode, _isRu)}. ${publishModeHelp(existing.mode, _isRu)}',
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _date,
                    decoration: InputDecoration(
                      labelText: _tr('Date (YYYY-MM-DD)', 'Дата (ГГГГ-ММ-ДД)'),
                      suffixIcon: IconButton(
                        tooltip: _tr('Choose date', 'Выбрать дату'),
                        onPressed: _pickDate,
                        icon: const Icon(FluentIcons.calendar_20_regular),
                      ),
                    ),
                    onChanged: (_) => setState(() {
                      _dst = null;
                      _shiftAccepted = false;
                    }),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _time,
                    decoration: InputDecoration(
                      labelText: _tr('Time (HH:MM)', 'Время (ЧЧ:ММ)'),
                      suffixIcon: IconButton(
                        tooltip: _tr('Choose time', 'Выбрать время'),
                        onPressed: _pickTime,
                        icon: const Icon(FluentIcons.clock_20_regular),
                      ),
                    ),
                    onChanged: (_) => setState(() {
                      _dst = null;
                      _shiftAccepted = false;
                    }),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            DropdownMenu<String>(
              controller: _zone,
              expandedInsets: EdgeInsets.zero,
              enableFilter: true,
              requestFocusOnTap: true,
              menuHeight: 320,
              label: Text(_tr('Time zone (IANA)', 'Часовой пояс (IANA)')),
              initialSelection: _zoneId,
              dropdownMenuEntries: [
                for (final id in _zoneIds)
                  DropdownMenuEntry(value: id, label: id),
              ],
              onSelected: (value) {
                if (value == null) return;
                setState(() {
                  _zoneId = value;
                  _dst = null;
                  _shiftAccepted = false;
                });
              },
            ),
            if (_zones == null)
              Text(
                _tr(
                  'Windows time zone data (ICU) is unavailable; only UTC can be used.',
                  'Данные часовых поясов Windows (ICU) недоступны; доступно только UTC.',
                ),
              )
            else if (_zones!.dataVersion case final String version)
              Text(
                _tr(
                  'Time zone rules: Windows ICU $version',
                  'Правила часовых поясов: Windows ICU $version',
                ),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ..._dstControls(),
            const SizedBox(height: 8),
            Semantics(
              liveRegion: true,
              child: Text(
                schedule != null
                    ? publishScheduleText(schedule, _isRu)
                    : evaluation.issue ?? '',
                style: TextStyle(
                  color: schedule != null
                      ? null
                      : VexumiColors.of(context).warning,
                ),
              ),
            ),
            if (_mode != PublishJobMode.reminder) ...[
              const SizedBox(height: 16),
              DropdownButtonFormField<MissedPolicy>(
                isExpanded: true,
                initialValue: _missed,
                decoration: InputDecoration(
                  labelText: _tr(
                    'If the time is missed',
                    'Если время пропущено',
                  ),
                ),
                items: [
                  for (final policy in missedChoices)
                    DropdownMenuItem(
                      value: policy,
                      child: Text(missedName(policy)),
                    ),
                ],
                onChanged: (value) =>
                    setState(() => _missed = value ?? _missed),
              ),
            ],
            if (existing == null && _mode != PublishJobMode.reminder)
              CheckboxListTile(
                dense: true,
                value: _keepCopy,
                onChanged: (value) => setState(() => _keepCopy = value == true),
                title: Text(
                  _tr(
                    'Keep a private copy of the MP4 until the job finishes',
                    'Хранить отдельную копию MP4 до завершения задания',
                  ),
                ),
                subtitle: Text(
                  _tr(
                    'Protects against moving or overwriting the exported file${copyMb == null ? '' : '; uses about $copyMb MB'}.',
                    'Защищает от перемещения или перезаписи экспортированного файла${copyMb == null ? '' : '; займёт около $copyMb МБ'}.',
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(_tr('Cancel', 'Отмена')),
        ),
        FilledButton(
          onPressed: schedule == null
              ? null
              : () => Navigator.pop(
                  context,
                  PublishScheduleChoice(
                    mode: _mode,
                    schedule: schedule,
                    missedPolicy: _missed,
                    keepLocalCopy:
                        _keepCopy && _mode != PublishJobMode.reminder,
                  ),
                ),
          child: Text(
            existing == null
                ? _tr('Schedule', 'Запланировать')
                : _tr('Save', 'Сохранить'),
          ),
        ),
      ],
    );
  }
}

Future<void> showPublishQueueDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (context) => const PublishQueueDialog(),
);

/// Queue list with actions and history, and a month/week/day calendar.
class PublishQueueDialog extends ConsumerStatefulWidget {
  const PublishQueueDialog({super.key});

  @override
  ConsumerState<PublishQueueDialog> createState() => _PublishQueueDialogState();
}

enum _CalendarView { month, week, day }

class _PublishQueueDialogState extends ConsumerState<PublishQueueDialog> {
  String? _notice;
  bool _showFinished = false;
  _CalendarView _view = _CalendarView.month;
  late DateTime _anchor;
  late String _zoneId;
  PublishTimeZones? _zones;
  List<String> _zoneIds = const ['Etc/UTC'];
  late final TextEditingController _zone;

  bool get _isRu => ref.read(settingsProvider).language == AppLanguage.ru;
  String _tr(String en, String ru) => _isRu ? ru : en;
  PublishQueueNotifier get _queue => ref.read(publishQueueProvider.notifier);

  @override
  void initState() {
    super.initState();
    _zones = ref.read(publishTimeZonesProvider);
    final zones = _zones;
    if (zones != null) {
      try {
        _zoneIds = zones.zoneIds();
      } on Object {
        _zoneIds = const ['Etc/UTC'];
      }
    }
    _zoneId = zones?.defaultZoneId ?? 'Etc/UTC';
    if (!_zoneIds.contains(_zoneId)) _zoneIds = [..._zoneIds, _zoneId];
    _zone = TextEditingController(text: _zoneId);
    final wall = _localize(
      zones,
      _zoneId,
      ref.read(publishClockProvider).nowUtc(),
    ).wall;
    _anchor = DateTime.utc(wall.year, wall.month, wall.day);
    Future.microtask(() {
      if (mounted) _queue.refresh();
    });
  }

  @override
  void dispose() {
    _zone.dispose();
    super.dispose();
  }

  void _run(void Function() action) {
    try {
      action();
      setState(() => _notice = null);
    } on PublishQueueReadOnly {
      setState(
        () => _notice = _tr(
          'The queue is read-only.',
          'Очередь доступна только для чтения.',
        ),
      );
    } on PublishJobConflict {
      _queue.refresh();
      setState(
        () => _notice = _tr(
          'The job changed meanwhile. Check it again.',
          'Задание изменилось. Проверьте его снова.',
        ),
      );
    } on StateError {
      _queue.refresh();
      setState(
        () => _notice = _tr(
          'This action is no longer available for the job.',
          'Это действие для задания больше недоступно.',
        ),
      );
    }
  }

  void _result(PublishJobResult result) => setState(
    () => _notice = result.issues.isEmpty ? null : result.issues.join('\n'),
  );

  Future<void> _reschedule(PublishJob job) async {
    final choice = await showPublishScheduleDialog(
      context,
      modes: {job.mode},
      existing: job,
    );
    if (choice == null || !mounted) return;
    _run(
      () => _result(
        _queue.reschedule(
          job.id,
          choice.schedule,
          missedPolicy: choice.missedPolicy,
          isRu: _isRu,
        ),
      ),
    );
  }

  /// Moves a job by whole days or hours in its own zone, keeping the wall
  /// time. A repeated or skipped result opens the full dialog.
  Future<void> _shift(PublishJob job, Duration delta) async {
    if (!(job.state.editable || job.state == PublishJobState.due)) return;
    final wall = parsePublishWallTime(job.schedule.wallTime);
    final zones = _zones;
    if (wall == null) return;
    final target = wall.add(delta);
    PublishSchedule? schedule;
    if (zones == null || !zones.isValid(job.schedule.timeZoneId)) {
      schedule = job.schedule.timeZoneId == 'Etc/UTC'
          ? PublishSchedule(
              instantUtc: target,
              timeZoneId: 'Etc/UTC',
              wallTime: publishWallTimeText(target),
              offsetMinutes: 0,
            )
          : null;
    } else {
      schedule = publishScheduleFor(zones, job.schedule.timeZoneId, target);
    }
    if (schedule == null) {
      await _reschedule(job);
      return;
    }
    _run(() => _result(_queue.reschedule(job.id, schedule!, isRu: _isRu)));
  }

  List<Widget> _actions(PublishJob job, bool readOnly) {
    if (readOnly) return const [];
    final state = job.state;
    Widget button(String label, VoidCallback onPressed) =>
        TextButton(onPressed: onPressed, child: Text(label));
    final safeFailure =
        state == PublishJobState.failed ||
        (state == PublishJobState.needsAttention &&
            job.attention != PublishJobAttention.reconciliation);
    return [
      if (job.mode == PublishJobMode.reminder && state == PublishJobState.due)
        button(
          _tr('Mark as published', 'Отметить опубликованным'),
          () => _run(() => _queue.completeReminder(job.id)),
        ),
      if (state == PublishJobState.paused)
        button(
          _tr('Resume', 'Возобновить'),
          () => _run(() => _queue.resumeJob(job.id)),
        )
      else if (canTransitionPublishJob(state, PublishJobState.paused))
        button(
          _tr('Pause', 'Приостановить'),
          () => _run(() => _queue.pauseJob(job.id)),
        ),
      if (state.editable || state == PublishJobState.due)
        button(_tr('Reschedule', 'Перенести'), () => _reschedule(job)),
      if (state == PublishJobState.needsAttention &&
          job.attention != PublishJobAttention.reconciliation)
        button(
          _tr('Return to schedule', 'Вернуть в расписание'),
          () => _run(() => _result(_queue.restoreJob(job.id, isRu: _isRu))),
        ),
      if (safeFailure && job.mode != PublishJobMode.reminder)
        button(
          _tr('Publish now', 'Опубликовать сейчас'),
          () => _run(() => _result(_queue.retryNow(job.id, isRu: _isRu))),
        ),
      if (canTransitionPublishJob(state, PublishJobState.skipped))
        button(
          _tr('Skip', 'Пропустить'),
          () => _run(() => _queue.skipJob(job.id)),
        ),
      if (state == PublishJobState.running ||
          canTransitionPublishJob(state, PublishJobState.cancelled))
        button(
          state == PublishJobState.running
              ? _tr('Stop', 'Остановить')
              : _tr('Cancel job', 'Отменить задание'),
          () => _run(() => _queue.cancelJob(job.id)),
        ),
    ];
  }

  String _eventText(PublishJobEvent event) {
    final local = event.at.toLocal();
    final time =
        '${local.year}-${_two(local.month)}-${_two(local.day)} '
        '${_two(local.hour)}:${_two(local.minute)}:${_two(local.second)}';
    return [
      time,
      [
        if (event.from != null) publishJobStateName(event.from!, _isRu),
        publishJobStateName(event.to, _isRu),
      ].join(' → '),
      event.reason,
      if (event.attention != null)
        publishAttentionName(event.attention!, _isRu),
      if (event.message != null) event.message!,
    ].join(' · ');
  }

  Widget _jobTile(PublishJob job, bool readOnly) {
    final colors = VexumiColors.of(context);
    final attention = job.attention;
    final stateText = publishJobStateName(job.state, _isRu);
    final color = switch (job.state) {
      PublishJobState.needsAttention || PublishJobState.failed => colors.danger,
      PublishJobState.due || PublishJobState.waitingRetry => colors.warning,
      PublishJobState.published ||
      PublishJobState.deliveredToInbox ||
      PublishJobState.manuallyCompleted ||
      PublishJobState.platformScheduled => colors.success,
      _ => colors.textSecondary,
    };
    final actions = _actions(job, readOnly);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: colors.surfaceElevated,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    publishJobTitle(job),
                    style: Theme.of(context).textTheme.titleSmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Semantics(
                  label: '${_tr('State', 'Состояние')}: $stateText',
                  excludeSemantics: true,
                  child: Text(
                    stateText,
                    style: TextStyle(color: color, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            Text(
              '${publishDestinationName(job.destination, _isRu)} · ${publishModeName(job.mode, _isRu)}',
            ),
            Text(publishScheduleText(job.schedule, _isRu)),
            if (attention != null)
              Text(
                publishAttentionName(attention, _isRu),
                style: TextStyle(color: colors.danger),
              ),
            if (job.lastError case final String error when error.isNotEmpty)
              Text(error, maxLines: 3, overflow: TextOverflow.ellipsis),
            if (job.state == PublishJobState.platformScheduled)
              Text(
                _tr(
                  'The video is on YouTube as private; YouTube publishes it at this time. Change or cancel it in YouTube Studio.',
                  'Видео на YouTube как приватное; YouTube опубликует его в это время. Изменить или отменить публикацию можно в YouTube Studio.',
                ),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (job.localCopy != null)
              Text(
                _tr(
                  'A private MP4 copy is kept for this job.',
                  'Для задания хранится отдельная копия MP4.',
                ),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (actions.isNotEmpty) Wrap(spacing: 4, children: actions),
            ExpansionTile(
              dense: true,
              title: Text(_tr('History', 'История')),
              children: [
                for (final event in _queue.history(job.id).reversed)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: SelectableText(_eventText(event)),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(PublishQueueState queue, bool readOnly) {
    final active = queue.jobs.where((job) => !job.state.isTerminal).toList()
      ..sort((a, b) => a.runAtUtc.compareTo(b.runAtUtc));
    final finished = queue.jobs.where((job) => job.state.isTerminal).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        if (active.isEmpty)
          Text(
            _tr(
              'No scheduled publications.',
              'Нет запланированных публикаций.',
            ),
          ),
        for (final job in active) _jobTile(job, readOnly),
        if (finished.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 4),
            child: CompactSwitchTile(
              value: _showFinished,
              onChanged: (value) => setState(() => _showFinished = value),
              outlined: false,
              title: _tr(
                'Show finished (${finished.length})',
                'Показать завершённые (${finished.length})',
              ),
            ),
          ),
        if (_showFinished)
          for (final job in finished) _jobTile(job, readOnly),
      ],
    );
  }

  int get _firstWeekday =>
      // MaterialLocalizations: 0 = Sunday.
      MaterialLocalizations.of(context).firstDayOfWeekIndex;

  DateTime _weekStart(DateTime day) {
    final weekday = day.weekday % 7; // Sunday = 0
    final back = (weekday - _firstWeekday) % 7;
    return day.subtract(Duration(days: back));
  }

  void _move(int direction) => setState(() {
    _anchor = switch (_view) {
      _CalendarView.month => DateTime.utc(
        _anchor.year,
        _anchor.month + direction,
        1,
      ),
      _CalendarView.week => _anchor.add(Duration(days: 7 * direction)),
      _CalendarView.day => _anchor.add(Duration(days: direction)),
    };
  });

  Widget _chip(
    PublishJob job,
    DateTime wall,
    bool readOnly, {
    bool wide = false,
  }) {
    final colors = VexumiColors.of(context);
    final label =
        '${_two(wall.hour)}:${_two(wall.minute)} ${publishJobTitle(job)}';
    final movable =
        !readOnly && (job.state.editable || job.state == PublishJobState.due);
    final description = [
      publishJobTitle(job),
      publishDestinationName(job.destination, _isRu),
      _wallText(wall),
      publishJobStateName(job.state, _isRu),
      if (job.attention != null) publishAttentionName(job.attention!, _isRu),
    ].join(', ');
    final isAttention = job.state == PublishJobState.needsAttention;
    final body = Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: isAttention
            ? colors.danger.withValues(alpha: .18)
            : colors.primaryMuted,
        borderRadius: BorderRadius.circular(5),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: movable ? () => _reschedule(job) : null,
          borderRadius: BorderRadius.circular(5),
          hoverColor: isAttention
              ? colors.danger.withValues(alpha: .26)
              : colors.selectedMutedHoverOverlay,
          highlightColor: isAttention
              ? colors.danger.withValues(alpha: .34)
              : colors.selectedMutedPressedOverlay,
          focusColor: colors.focusOverlay,
          child: SizedBox(
            width: wide ? double.infinity : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: colors.textPrimary),
              ),
            ),
          ),
        ),
      ),
    );
    return CallbackShortcuts(
      bindings: movable
          ? {
              const SingleActivator(
                LogicalKeyboardKey.arrowRight,
                alt: true,
              ): () =>
                  _shift(job, const Duration(days: 1)),
              const SingleActivator(
                LogicalKeyboardKey.arrowLeft,
                alt: true,
              ): () =>
                  _shift(job, const Duration(days: -1)),
              const SingleActivator(
                LogicalKeyboardKey.arrowDown,
                alt: true,
              ): () =>
                  _shift(job, const Duration(hours: 1)),
              const SingleActivator(
                LogicalKeyboardKey.arrowUp,
                alt: true,
              ): () =>
                  _shift(job, const Duration(hours: -1)),
            }
          : const {},
      child: Tooltip(
        // The Semantics below already carries the description and hint.
        excludeFromSemantics: true,
        message: movable
            ? '$description\n${_tr('Alt+←/→: move by a day, Alt+↑/↓: by an hour, Enter: reschedule', 'Alt+←/→: на день, Alt+↑/↓: на час, Enter: перенести')}'
            : description,
        child: Semantics(
          button: true,
          label: description,
          hint: movable
              ? _tr(
                  'Alt plus arrow keys move the job',
                  'Alt и стрелки переносят задание',
                )
              : null,
          excludeSemantics: true,
          child: movable
              ? Draggable<(PublishJob, DateTime)>(
                  data: (job, wall),
                  feedback: Material(
                    color: Colors.transparent,
                    child: SizedBox(width: 160, child: body),
                  ),
                  childWhenDragging: Opacity(opacity: .4, child: body),
                  child: body,
                )
              : body,
        ),
      ),
    );
  }

  Widget _calendar(PublishQueueState queue, bool readOnly) {
    final colors = VexumiColors.of(context);
    final byDay = <DateTime, List<(PublishJob, DateTime)>>{};
    for (final job in queue.jobs) {
      if (job.state.isTerminal && !_showFinished) continue;
      final wall = _localize(_zones, _zoneId, job.schedule.instantUtc).wall;
      final day = DateTime.utc(wall.year, wall.month, wall.day);
      (byDay[day] ??= []).add((job, wall));
    }
    for (final list in byDay.values) {
      list.sort((a, b) => a.$2.compareTo(b.$2));
    }
    final today = () {
      final wall = _localize(
        _zones,
        _zoneId,
        ref.read(publishClockProvider).nowUtc(),
      ).wall;
      return DateTime.utc(wall.year, wall.month, wall.day);
    }();
    final localizations = MaterialLocalizations.of(context);
    String weekdayName(DateTime day) =>
        localizations.narrowWeekdays[day.weekday % 7];
    Widget cell(
      DateTime day,
      List<(PublishJob, DateTime)> jobs,
      List<(PublishJob, DateTime)> shown,
      bool dim,
      bool hovered,
    ) {
      return Container(
        decoration: BoxDecoration(
          border: Border.all(
            color: hovered ? colors.primary : colors.borderSubtle,
            width: hovered ? 2 : 1,
          ),
          color: day == today
              ? colors.primaryMuted.withValues(alpha: .18)
              : null,
        ),
        padding: const EdgeInsets.all(3),
        child: Semantics(
          container: true,
          label:
              '${localizations.formatFullDate(day)}, ${_tr('${jobs.length} jobs', 'заданий: ${jobs.length}')}',
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ExcludeSemantics(
                  child: Text(
                    '${day.day}',
                    style: TextStyle(
                      color: dim ? colors.textMuted : colors.textPrimary,
                      fontWeight: day == today ? FontWeight.w700 : null,
                    ),
                  ),
                ),
                for (final (job, wall) in shown)
                  _chip(job, wall, readOnly, wide: true),
                if (jobs.length > shown.length)
                  Text(
                    '+${jobs.length - shown.length}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ),
          ),
        ),
      );
    }

    Widget dayCell(DateTime day, {required bool dim, int max = 3}) {
      final jobs = byDay[day] ?? const [];
      final shown = jobs.take(max).toList();
      // Dropping a job keeps its wall time and moves it by whole days in its
      // own zone, like Alt+arrows.
      return DragTarget<(PublishJob, DateTime)>(
        onAcceptWithDetails: (details) {
          final (job, wall) = details.data;
          final days = day
              .difference(DateTime.utc(wall.year, wall.month, wall.day))
              .inDays;
          if (days != 0) unawaited(_shift(job, Duration(days: days)));
        },
        builder: (context, candidates, _) =>
            cell(day, jobs, shown, dim, candidates.isNotEmpty),
      );
    }

    Widget body;
    switch (_view) {
      case _CalendarView.month:
        final first = DateTime.utc(_anchor.year, _anchor.month, 1);
        final start = _weekStart(first);
        body = Column(
          children: [
            // Each day cell announces its full date; the letters are visual.
            ExcludeSemantics(
              child: Row(
                children: [
                  for (var i = 0; i < 7; i++)
                    Expanded(
                      child: Center(
                        child: Text(weekdayName(start.add(Duration(days: i)))),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: Column(
                children: [
                  for (var week = 0; week < 6; week++)
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < 7; i++)
                            Expanded(
                              child: () {
                                final day = start.add(
                                  Duration(days: week * 7 + i),
                                );
                                return dayCell(
                                  DateTime.utc(day.year, day.month, day.day),
                                  dim: day.month != _anchor.month,
                                  max: 2,
                                );
                              }(),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      case _CalendarView.week:
        final start = _weekStart(_anchor);
        body = Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < 7; i++)
              Expanded(
                child: () {
                  final day = start.add(Duration(days: i));
                  final utcDay = DateTime.utc(day.year, day.month, day.day);
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Text('${weekdayName(utcDay)} ${utcDay.day}'),
                      ),
                      Expanded(child: dayCell(utcDay, dim: false, max: 50)),
                    ],
                  );
                }(),
              ),
          ],
        );
      case _CalendarView.day:
        final jobs = byDay[_anchor] ?? const [];
        body = ListView(
          children: [
            if (jobs.isEmpty)
              Text(
                _tr(
                  'Nothing scheduled on this day.',
                  'На этот день ничего не запланировано.',
                ),
              ),
            for (final (job, wall) in jobs) ...[
              _chip(job, wall, readOnly, wide: true),
              Padding(
                padding: const EdgeInsets.only(left: 8, bottom: 8),
                child: Text(
                  '${publishDestinationName(job.destination, _isRu)} · ${publishJobStateName(job.state, _isRu)}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ],
        );
    }
    final title = switch (_view) {
      _CalendarView.month => localizations.formatMonthYear(_anchor),
      _CalendarView.week => () {
        final start = _weekStart(_anchor);
        final end = start.add(const Duration(days: 6));
        return '${localizations.formatMediumDate(start)} – ${localizations.formatMediumDate(end)}';
      }(),
      _CalendarView.day => localizations.formatFullDate(_anchor),
    };
    // A small window scrolls the calendar instead of squeezing the grid.
    return LayoutBuilder(
      builder: (context, constraints) {
        final content = Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SegmentedButton<_CalendarView>(
                    segments: [
                      ButtonSegment(
                        value: _CalendarView.month,
                        label: Text(_tr('Month', 'Месяц')),
                      ),
                      ButtonSegment(
                        value: _CalendarView.week,
                        label: Text(_tr('Week', 'Неделя')),
                      ),
                      ButtonSegment(
                        value: _CalendarView.day,
                        label: Text(_tr('Day', 'День')),
                      ),
                    ],
                    selected: {_view},
                    onSelectionChanged: (value) =>
                        setState(() => _view = value.first),
                  ),
                  IconButton(
                    tooltip: _tr('Previous', 'Назад'),
                    onPressed: () => _move(-1),
                    icon: const Icon(FluentIcons.chevron_left_20_regular),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _anchor = today),
                    child: Text(_tr('Today', 'Сегодня')),
                  ),
                  IconButton(
                    tooltip: _tr('Next', 'Вперёд'),
                    onPressed: () => _move(1),
                    icon: const Icon(FluentIcons.chevron_right_20_regular),
                  ),
                  Semantics(
                    header: true,
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  SizedBox(
                    width: 260,
                    child: DropdownMenu<String>(
                      controller: _zone,
                      expandedInsets: EdgeInsets.zero,
                      enableFilter: true,
                      requestFocusOnTap: true,
                      menuHeight: 320,
                      label: Text(
                        _tr('Show in time zone', 'Показывать в поясе'),
                      ),
                      initialSelection: _zoneId,
                      dropdownMenuEntries: [
                        for (final id in _zoneIds)
                          DropdownMenuEntry(value: id, label: id),
                      ],
                      onSelected: (value) {
                        if (value != null) setState(() => _zoneId = value);
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(child: body),
            ],
          ),
        );
        const minimum = 560.0;
        return constraints.maxHeight >= minimum
            ? content
            : SingleChildScrollView(
                child: SizedBox(height: minimum, child: content),
              );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(settingsProvider.select((s) => s.language));
    final queue = ref.watch(publishQueueProvider);
    final scheduler = ref.watch(publishSchedulerProvider);
    final colors = VexumiColors.of(context);
    final readOnly = queue.readOnly;
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      backgroundColor: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
        side: BorderSide(color: colors.border),
      ),
      child: SizedBox(
        width: 1000,
        height: 780,
        child: DefaultTabController(
          length: 2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 8, 0),
                child: Row(
                  children: [
                    Icon(
                      FluentIcons.calendar_clock_20_regular,
                      color: colors.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _tr('Publication queue', 'Очередь публикаций'),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: _tr('Close', 'Закрыть'),
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(FluentIcons.dismiss_20_regular),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _tr(
                        'Local schedules and reminders run only while Vexumi is open and the computer is on. YouTube scheduled publications are published by YouTube.',
                        'Локальные расписания и напоминания работают, только пока Vexumi открыт и компьютер включён. Отложенные публикации YouTube выполняет сам YouTube.',
                      ),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (readOnly)
                      Text(
                        _tr(
                          'The queue was created by a newer Vexumi version and is read-only.',
                          'Очередь создана более новой версией Vexumi и доступна только для чтения.',
                        ),
                        style: TextStyle(color: colors.warning),
                      )
                    else if (scheduler.readOnly)
                      Text(
                        _tr(
                          'Another Vexumi window runs the queue; this window does not send jobs.',
                          'Очередь выполняет другое окно Vexumi; это окно задания не отправляет.',
                        ),
                        style: TextStyle(color: colors.warning),
                      ),
                    if (queue.paused)
                      Text(
                        _tr(
                          'The queue is paused: nothing starts automatically.',
                          'Очередь приостановлена: ничего не запускается автоматически.',
                        ),
                        style: TextStyle(color: colors.warning),
                      ),
                    if (!readOnly)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          onPressed: () => _run(
                            queue.paused
                                ? _queue.resumeQueue
                                : _queue.pauseQueue,
                          ),
                          icon: Icon(
                            queue.paused
                                ? FluentIcons.play_20_regular
                                : FluentIcons.pause_20_regular,
                          ),
                          label: Text(
                            queue.paused
                                ? _tr('Resume queue', 'Возобновить очередь')
                                : _tr('Pause queue', 'Приостановить очередь'),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              TabBar(
                tabs: [
                  Tab(text: _tr('Queue', 'Очередь')),
                  Tab(text: _tr('Calendar', 'Календарь')),
                ],
              ),
              Expanded(
                child: TabBarView(
                  children: [
                    _list(queue, readOnly),
                    _calendar(queue, readOnly),
                  ],
                ),
              ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _notice!,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// In-app notice drawn in the root overlay, above every route and dialog, so
/// it stays visible and reachable for screen readers while Publish Studio is
/// open. One notice at a time; it closes by itself after [duration].
class PublishNoticeHost {
  PublishNoticeHost({this.duration = const Duration(seconds: 30)});

  final Duration duration;
  OverlayEntry? _entry;
  Timer? _timer;

  bool get visible => _entry != null;

  void show(
    BuildContext context, {
    required String text,
    required String actionLabel,
    required String closeLabel,
    required VoidCallback onAction,
  }) {
    final overlay = Navigator.maybeOf(context, rootNavigator: true)?.overlay;
    if (overlay == null) return;
    hide();
    final entry = OverlayEntry(
      builder: (context) => _PublishNotice(
        text: text,
        actionLabel: actionLabel,
        closeLabel: closeLabel,
        onAction: () {
          hide();
          onAction();
        },
        onClose: hide,
      ),
    );
    _entry = entry;
    overlay.insert(entry);
    _timer = Timer(duration, hide);
  }

  void hide() {
    _timer?.cancel();
    _timer = null;
    _entry?.remove();
    _entry = null;
  }
}

class _PublishNotice extends StatelessWidget {
  const _PublishNotice({
    required this.text,
    required this.actionLabel,
    required this.closeLabel,
    required this.onAction,
    required this.onClose,
  });

  final String text;
  final String actionLabel;
  final String closeLabel;
  final VoidCallback onAction;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colors = VexumiColors.of(context);
    return Positioned(
      left: 16,
      right: 16,
      bottom: 16,
      child: SafeArea(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Semantics(
              container: true,
              liveRegion: true,
              child: Material(
                elevation: 8,
                color: colors.surfaceElevated,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(VexumiSpacing.radiusLg),
                  side: BorderSide(color: colors.primary),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
                  child: Row(
                    children: [
                      Icon(
                        FluentIcons.calendar_clock_20_regular,
                        color: colors.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          text,
                          style: TextStyle(color: colors.textPrimary),
                        ),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: colors.primary,
                        ),
                        onPressed: onAction,
                        child: Text(actionLabel),
                      ),
                      IconButton(
                        tooltip: closeLabel,
                        onPressed: onClose,
                        icon: Icon(
                          FluentIcons.dismiss_20_regular,
                          color: colors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Jobs the user must look at now: attention or a due reminder.
Iterable<PublishJob> publishJobsNeedingUser(Iterable<PublishJob> jobs) =>
    jobs.where(
      (job) =>
          job.state == PublishJobState.needsAttention ||
          (job.mode == PublishJobMode.reminder &&
              job.state == PublishJobState.due),
    );

/// Jobs that will not run if Vexumi closes now: a running transfer or a local
/// job, an upcoming reminder or a YouTube upload still to do within [window].
List<PublishJob> publishJobsBlockingExit(
  Iterable<PublishJob> jobs,
  DateTime nowUtc, {
  Duration window = const Duration(hours: 1),
}) => [
  for (final job in jobs)
    if (job.state == PublishJobState.running ||
        job.state == PublishJobState.cancelRequested ||
        ({
              PublishJobState.scheduled,
              PublishJobState.due,
              PublishJobState.waitingRetry,
            }.contains(job.state) &&
            // A due reminder has already been shown.
            !(job.mode == PublishJobMode.reminder &&
                job.state == PublishJobState.due) &&
            job.runAtUtc.isBefore(nowUtc.add(window))))
      job,
];
