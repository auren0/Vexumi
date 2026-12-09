import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/integrations/publish_queue.dart';
import 'package:vexumi/integrations/publish_scheduler.dart';
import 'package:vexumi/integrations/publish_time_zones.dart';
import 'package:vexumi/integrations/verified_publish_media.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/dialogs/publish_queue_view.dart';
import 'package:vexumi/ui/widgets/dialogs/publishing_center_dialog.dart';

class _Clock implements PublishClock {
  _Clock(this.now);
  DateTime now;
  @override
  DateTime nowUtc() => now;
  @override
  Duration monotonic() => Duration.zero;
}

/// Windows ICU with a fixed default zone, so the tests do not depend on the
/// zone of the machine that runs them.
class _Berlin implements PublishTimeZones {
  _Berlin(this.icu);
  final PublishTimeZones icu;
  @override
  String get defaultZoneId => 'Europe/Berlin';
  @override
  String? get dataVersion => icu.dataVersion;
  @override
  bool isValid(String zoneId) => icu.isValid(zoneId);
  @override
  List<String> zoneIds() => icu.zoneIds();
  @override
  ({DateTime wall, int offsetMinutes}) localize(String zoneId, DateTime instantUtc) =>
      icu.localize(zoneId, instantUtc);
  @override
  PublishWallTimeResolution resolve(String zoneId, DateTime wall) =>
      icu.resolve(zoneId, wall);
}

void main() {
  final icu = PublishTimeZones.instance;
  late Directory local;
  late SqliteCacheService cache;
  late ProviderContainer container;
  late _Clock clock;

  var seed = 0;

  setUp(() async {
    seed = 0;
    local = await Directory.systemTemp.createTemp('vexumi-stage954-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: local.path);
    clock = _Clock(DateTime.utc(2026, 1, 10, 12));
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        publishClockProvider.overrideWithValue(clock),
        publishSchedulerAutoTickProvider.overrideWithValue(false),
        publishTimeZonesProvider.overrideWithValue(_Berlin(icu!)),
      ],
    );
    container.read(settingsProvider.notifier)
      ..setLanguage(AppLanguage.en)
      ..setAutosaveEnabled(false);
  });

  tearDown(() async {
    container.dispose();
    cache.dispose();
    await local.delete(recursive: true);
  });

  PublishJob job(
    String title, {
    required DateTime atUtc,
    PublishDestination destination = PublishDestination.youtubeVideo,
    PublishJobMode mode = PublishJobMode.localScheduled,
    PublishJobState state = PublishJobState.scheduled,
    PublishJobAttention? attention,
  }) {
    seed++;
    final wall = icu!.localize('Europe/Berlin', atUtc);
    final value = PublishJob(
      id: 'job-$seed',
      draftId: 'draft-$seed',
      attemptId: 'attempt-$seed',
      destination: destination,
      operation: destination.isYouTube
          ? PublishOperation.youtubeVideo
          : destination == PublishDestination.tiktok
          ? PublishOperation.tiktokDirectPost
          : PublishOperation.instagramReels,
      accountId: 'account',
      mode: mode,
      schedule: PublishSchedule(
        instantUtc: atUtc,
        timeZoneId: 'Europe/Berlin',
        wallTime: publishWallTimeText(wall.wall),
        offsetMinutes: wall.offsetMinutes,
      ),
      state: state,
      attention: attention,
      filePath: r'C:\exports\clip.mp4',
      fingerprint: PublishFileFingerprint(10, 1, '$seed'.padLeft(64, '0')),
      metadataSnapshot: {'title': title},
      createdAt: clock.now,
      updatedAt: clock.now,
    );
    return cache.savePublishJob(
      value,
      expectedRevision: 0,
      event: PublishJobEvent(jobId: value.id, at: clock.now, to: state, reason: 'created'),
    );
  }

  Future<void> pumpHost(
    WidgetTester tester,
    void Function(BuildContext) open, {
    AppThemeMode theme = AppThemeMode.dark,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(themeMode: theme),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => open(context),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> enterWall(WidgetTester tester, String date, String time) async {
    await tester.enterText(find.widgetWithText(TextField, 'Date (YYYY-MM-DD)'), date);
    await tester.enterText(find.widgetWithText(TextField, 'Time (HH:MM)'), time);
    await tester.pumpAndSettle();
  }

  FilledButton scheduleButton(WidgetTester tester) =>
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Schedule'));

  group('schedule dialog', () {
    testWidgets('a repeated wall time needs an explicit choice', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      PublishScheduleChoice? choice;
      await pumpHost(tester, (context) async {
        choice = await showPublishScheduleDialog(
          context,
          modes: publishJobModesFor(PublishDestination.tiktok),
        );
      });
      await enterWall(tester, '2026-10-25', '02:30');
      expect(find.textContaining('occurs twice'), findsOneWidget);
      expect(scheduleButton(tester).onPressed, isNull);
      await tap(tester, find.textContaining('Second · UTC+01:00'));
      expect(scheduleButton(tester).onPressed, isNotNull);
      await tap(tester, find.widgetWithText(FilledButton, 'Schedule'));
      expect(choice!.mode, PublishJobMode.localScheduled);
      expect(choice!.schedule.dstResolution, PublishDstResolution.later);
      expect(choice!.schedule.offsetMinutes, 60);
      expect(choice!.schedule.instantUtc, DateTime.utc(2026, 10, 25, 1, 30));
      expect(choice!.schedule.wallTime, '2026-10-25T02:30:00');
      expect(choice!.keepLocalCopy, isFalse);
    });

    testWidgets('a skipped wall time is shifted only after confirmation', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      PublishScheduleChoice? choice;
      await pumpHost(tester, (context) async {
        choice = await showPublishScheduleDialog(
          context,
          modes: publishJobModesFor(PublishDestination.instagramReels),
        );
      });
      await enterWall(tester, '2026-03-29', '02:30');
      expect(find.textContaining('does not exist'), findsOneWidget);
      expect(scheduleButton(tester).onPressed, isNull);
      await tap(tester, find.byType(CheckboxListTile).first);
      await tap(tester, find.widgetWithText(FilledButton, 'Schedule'));
      expect(choice!.schedule.dstResolution, PublishDstResolution.shiftedForward);
      expect(choice!.schedule.instantUtc, DateTime.utc(2026, 3, 29, 1));
    });

    testWidgets('YouTube lead time, copy option and Russian labels', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      PublishScheduleChoice? choice;
      await pumpHost(tester, (context) async {
        choice = await showPublishScheduleDialog(
          context,
          modes: publishJobModesFor(PublishDestination.youtubeVideo),
          fileSize: 3 << 20,
        );
      });
      // 12:00 UTC is 13:00 in Berlin; 13:10 is too close for YouTube.
      await enterWall(tester, '2026-01-10', '13:10');
      expect(find.textContaining('at least 15 minutes'), findsOneWidget);
      expect(scheduleButton(tester).onPressed, isNull);
      await tap(tester, find.text('Send from Vexumi on schedule'));
      expect(scheduleButton(tester).onPressed, isNotNull);
      expect(find.textContaining('about 3 MB'), findsOneWidget);
      await tap(tester, find.textContaining('Keep a private copy'));
      await tap(tester, find.widgetWithText(FilledButton, 'Schedule'));
      expect(choice!.mode, PublishJobMode.localScheduled);
      expect(choice!.keepLocalCopy, isTrue);
      expect(choice!.schedule.instantUtc, DateTime.utc(2026, 1, 10, 12, 10));

      container.read(settingsProvider.notifier).setLanguage(AppLanguage.ru);
      await tap(tester, find.text('Open'));
      expect(find.text('Запланировать публикацию'), findsOneWidget);
      await tap(tester, find.text('Только напоминание'));
      expect(find.textContaining('Хранить отдельную копию'), findsNothing);
      await tap(tester, find.text('Отмена'));
    });
  });

  group('queue dialog', () {
    void seedJobs() {
      job('Alpha', atUtc: DateTime.utc(2026, 1, 12, 17));
      job(
        'Beta',
        atUtc: DateTime.utc(2026, 1, 11, 9),
        destination: PublishDestination.tiktok,
        state: PublishJobState.needsAttention,
        attention: PublishJobAttention.fileMissing,
      );
      job(
        'Gamma',
        atUtc: DateTime.utc(2026, 1, 10, 11, 30),
        destination: PublishDestination.instagramReels,
        mode: PublishJobMode.reminder,
        state: PublishJobState.due,
      );
      job('Delta', atUtc: DateTime.utc(2026, 1, 9, 10), state: PublishJobState.published);
    }

    testWidgets('all themes and languages keep labels, semantics and layout', (tester) async {
      seedJobs();
      final semantics = tester.ensureSemantics();
      try {
        for (final size in const [Size(1280, 900), Size(395, 610)]) {
          await tester.binding.setSurfaceSize(size);
          for (final language in AppLanguage.values) {
            container.read(settingsProvider.notifier).setLanguage(language);
            final ru = language == AppLanguage.ru;
            for (final theme in AppThemeMode.values) {
              await pumpHost(tester, showPublishQueueDialog, theme: theme);
              expect(find.text(ru ? 'Очередь публикаций' : 'Publication queue'), findsOneWidget);
              expect(find.textContaining(ru ? 'только пока Vexumi открыт' : 'only while Vexumi is open'), findsOneWidget);
              // Sorted by time: the due reminder comes first.
              expect(find.text('Gamma'), findsOneWidget);
              expect(find.text('Delta'), findsNothing);
              if (size.width > 1000) {
                expect(find.text('Alpha'), findsOneWidget);
                expect(find.text(ru ? 'MP4 не найден' : 'MP4 missing'), findsOneWidget);
                expect(
                  find.bySemanticsLabel(ru ? 'Состояние: Требует внимания' : 'State: Needs attention'),
                  findsOneWidget,
                );
              }
              await tap(tester, find.text(ru ? 'Календарь' : 'Calendar'));
              expect(find.bySemanticsLabel(RegExp('Gamma')), findsWidgets);
              expect(tester.takeException(), isNull, reason: '${theme.name} $language $size');
              await tap(tester, find.byTooltip(ru ? 'Закрыть' : 'Close'));
            }
          }
        }
      } finally {
        semantics.dispose();
        await tester.binding.setSurfaceSize(null);
      }
    });

    testWidgets('job actions, finished jobs and history', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      seedJobs();
      await pumpHost(tester, showPublishQueueDialog);
      Finder action(String title, String label) => find.descendant(
        of: find.ancestor(of: find.text(title), matching: find.byType(Card)),
        matching: find.widgetWithText(TextButton, label),
      );
      await tap(tester, action('Alpha', 'Pause'));
      expect(cache.getPublishJob('job-1')!.state, PublishJobState.paused);
      await tap(tester, action('Alpha', 'Resume'));
      expect(cache.getPublishJob('job-1')!.state, PublishJobState.scheduled);

      await tap(tester, action('Gamma', 'Mark as published'));
      expect(cache.getPublishJob('job-3')!.state, PublishJobState.manuallyCompleted);

      await tap(tester, find.text('Pause queue'));
      expect(container.read(publishQueueProvider).paused, isTrue);
      expect(find.textContaining('The queue is paused'), findsOneWidget);
      await tap(tester, find.text('Resume queue'));
      expect(container.read(publishQueueProvider).paused, isFalse);

      await tap(tester, find.textContaining('Show finished'));
      expect(find.text('Delta'), findsOneWidget);
      await tap(tester, find.text('History').first);
      expect(find.textContaining('created'), findsWidgets);

      await tap(tester, action('Alpha', 'Cancel job'));
      expect(cache.getPublishJob('job-1')!.state, PublishJobState.cancelled);
    });

    testWidgets('calendar views and keyboard moving', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      seedJobs();
      await pumpHost(tester, showPublishQueueDialog);
      await tap(tester, find.text('Calendar'));
      expect(find.text('January 2026'), findsOneWidget);
      final alpha = find.text('18:00 Alpha');
      expect(alpha, findsOneWidget);

      Focus.of(tester.element(alpha)).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
      final moved = cache.getPublishJob('job-1')!;
      expect(moved.schedule.wallTime, '2026-01-13T18:00:00');
      expect(moved.schedule.instantUtc, DateTime.utc(2026, 1, 13, 17));
      expect(moved.state, PublishJobState.scheduled);
      expect(cache.getPublishJobEvents('job-1').last.reason, 'rescheduled');

      // Mouse: drag the job onto another day of the month grid.
      final gesture = await tester.startGesture(tester.getCenter(find.text('18:00 Alpha')));
      await tester.pump(const Duration(milliseconds: 50));
      final target = tester.getCenter(find.text('15'));
      for (var step = 1; step <= 5; step++) {
        final from = tester.getCenter(find.text('18:00 Alpha').first);
        await gesture.moveTo(Offset.lerp(from, target, step / 5)!);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(cache.getPublishJob('job-1')!.schedule.wallTime, '2026-01-15T18:00:00');

      // A job that needs the platform status is never moved.
      final attention = cache.getPublishJob('job-2')!;
      await tap(tester, find.text('Week'));
      expect(find.text('18:00 Alpha'), findsNothing); // next week
      expect(find.text('12:30 Gamma'), findsOneWidget);
      await tap(tester, find.text('Day'));
      expect(find.text('12:30 Gamma'), findsOneWidget);
      await tap(tester, find.byTooltip('Next'));
      expect(find.text('10:00 Beta'), findsOneWidget);
      expect(cache.getPublishJob('job-2')!.revision, attention.revision);

      // Showing the calendar in another zone moves the labels, not the jobs.
      await tap(tester, find.text('Month'));
      await tester.enterText(find.widgetWithText(TextField, 'Show in time zone'), 'Asia/Tokyo');
      await tester.pumpAndSettle();
      await tap(tester, find.text('Asia/Tokyo').last);
      expect(find.text('02:00 Alpha'), findsOneWidget);
      expect(cache.getPublishJob('job-1')!.schedule.timeZoneId, 'Europe/Berlin');
    });
  });

  testWidgets('Publish Studio opens the queue and counts jobs needing attention', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    job(
      'Beta',
      atUtc: DateTime.utc(2026, 1, 11, 9),
      state: PublishJobState.needsAttention,
      attention: PublishJobAttention.authorization,
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(themeMode: AppThemeMode.dark),
          home: const Scaffold(body: PublishingCenterDialog()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(tester, find.text('Queue · 1 need attention'));
    expect(find.text('Publication queue'), findsOneWidget);
    expect(find.text('Sign in again'), findsOneWidget);
    await tap(tester, find.byTooltip('Close').last);
    expect(find.text('Publication queue'), findsNothing);
  });

  testWidgets('a queue notice stays reachable above an open dialog', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final semantics = tester.ensureSemantics();
    final notice = PublishNoticeHost();
    addTearDown(notice.hide);
    var opened = 0;
    await pumpHost(tester, (context) {
      showPublishQueueDialog(context);
      notice.show(
        context,
        text: 'Time to publish: Gamma (Instagram Reels)',
        actionLabel: 'Open queue',
        closeLabel: 'Dismiss notice',
        onAction: () => opened++,
      );
    });
    expect(find.text('Publication queue'), findsOneWidget);
    // The modal barrier of the dialog does not hide the notice from semantics.
    expect(find.bySemanticsLabel('Time to publish: Gamma (Instagram Reels)'), findsOneWidget);
    await tap(tester, find.text('Open queue'));
    expect(opened, 1);
    expect(notice.visible, isFalse);

    await tester.tap(find.text('Open'), warnIfMissed: false);
    notice.show(
      tester.element(find.text('Publication queue')),
      text: 'Second',
      actionLabel: 'Open queue',
      closeLabel: 'Dismiss notice',
      onAction: () {},
    );
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('Dismiss notice'));
    expect(find.text('Second'), findsNothing);
    semantics.dispose();
  });

  testWidgets('a job scheduled on YouTube points to YouTube Studio; chips are announced once', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final semantics = tester.ensureSemantics();
    job(
      'On YouTube',
      atUtc: DateTime.utc(2026, 1, 12, 17),
      mode: PublishJobMode.platformScheduled,
      state: PublishJobState.platformScheduled,
    );
    await pumpHost(tester, showPublishQueueDialog);
    expect(find.textContaining('Change or cancel it in YouTube Studio'), findsOneWidget);
    expect(find.text('Cancel job'), findsNothing);

    // Calendar chips expose the description once, without the tooltip copy.
    job('Alpha', atUtc: DateTime.utc(2026, 1, 13, 17));
    container.read(publishQueueProvider.notifier).refresh();
    await tester.pumpAndSettle();
    await tap(tester, find.text('Calendar'));
    expect(
      find.bySemanticsLabel('Alpha, YouTube, 2026-01-13 18:00, Scheduled'),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel(RegExp(r'Alt\+')), findsNothing);
    semantics.dispose();
  });

  test('notice and exit warning select the right jobs', () {
    final now = clock.now;
    final scheduledSoon = job('Soon', atUtc: now.add(const Duration(minutes: 30)));
    final scheduledLater = job('Later', atUtc: now.add(const Duration(hours: 5)));
    final reminder = job(
      'Reminder',
      atUtc: now.subtract(const Duration(minutes: 1)),
      mode: PublishJobMode.reminder,
      state: PublishJobState.due,
    );
    final attention = job(
      'Attention',
      atUtc: now.add(const Duration(hours: 2)),
      state: PublishJobState.needsAttention,
      attention: PublishJobAttention.authorization,
    );
    final onYouTube = job(
      'On YouTube',
      atUtc: now.add(const Duration(minutes: 20)),
      mode: PublishJobMode.platformScheduled,
      state: PublishJobState.platformScheduled,
    );
    final jobs = [scheduledSoon, scheduledLater, reminder, attention, onYouTube];
    expect(publishJobsNeedingUser(jobs).map((j) => j.id), [reminder.id, attention.id]);
    expect(
      publishJobsBlockingExit(jobs, now).map((j) => j.id),
      [scheduledSoon.id],
    );
  });
}
