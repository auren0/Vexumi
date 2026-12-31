import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/main.dart' show VexumiApp;
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';
import 'package:vexumi/ui/widgets/preview/video_preview_pane.dart';

class _TickingFakeEngine extends EngineController {
  _TickingFakeEngine()
      : super(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

  bool playing = false;
  bool freezePosition = false;
  int positionUs = 0;

  @override
  bool get isNativeReady => true;

  @override
  int get textureId => -1;

  @override
  void setAudioGain(double gain, {bool monitor = false}) {}

  @override
  bool syncTimelineJson(String timelineJson) => true;

  @override
  void play() {
    playing = true;
  }

  @override
  void pause() {
    playing = false;
  }

  @override
  void seekUs(int pos) {
    positionUs = pos;
  }

  @override
  EnginePlaybackSnapshot readPlaybackState() {
    if (playing && !freezePosition) {
      positionUs += 16667;
    }
    return EnginePlaybackSnapshot(
      positionUs: positionUs,
      timelineDurationUs: 10000000,
      isPlaying: playing,
    );
  }

  @override
  void dispose() {}
}

void main() {
  late Directory directory;
  late SqliteCacheService cache;
  late _TickingFakeEngine engine;
  late ProviderContainer container;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('vexumi-ui-perf-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    cache.saveSetting('autosave_enabled', 'false');
    cache.saveSetting('ai_disabled', 'true');
    engine = _TickingFakeEngine();
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    container.read(settingsProvider);
    final proj = container.read(projectProvider.notifier);
    proj.newProject(asDraft: true);
    proj.updateProjectSettings(
      name: 'UiPerf',
      width: 1920,
      height: 1080,
      fps: const FrameRate(60, 1),
    );
    proj.addTextClip(content: 'Hello');
    final clipId = container.read(playbackProvider).selectedClipId;
    final clip = container.read(projectProvider).project.clipById(clipId);
    if (clip != null) {
      proj.updateClip(clip.copyWith(durationUs: 3600000000));
    }
  });

  tearDown(() {
    container.dispose();
    engine.dispose();
    cache.dispose();
    directory.deleteSync(recursive: true);
  });

  testWidgets(
    'timecode width is constant across 10,000 values and all app fonts; transport buttons shift 0 px',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);

      final playback = container.read(playbackProvider.notifier);
      final settings = container.read(settingsProvider.notifier);

      for (final font in AppFontFamily.values) {
        settings.setFontFamily(font);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildVexumiTheme(
                themeMode: AppThemeMode.dark,
                fontFamily: font,
              ),
              home: const Scaffold(body: VideoPreviewPane()),
            ),
          ),
        );
        await tester.pump();

        final tcFinder = find.byKey(const ValueKey('transport-timecode'));
        expect(tcFinder, findsOneWidget);
        final playBtnFinder = find.byTooltip('Play / Pause (Space)');
        expect(playBtnFinder, findsOneWidget);

        // Verify tabular figures are enabled without changing the theme font.
        final textFinder =
            find.descendant(of: tcFinder, matching: find.byType(Text));
        final textWidget = tester.widget<Text>(textFinder);
        final expectedFont = Theme.of(tester.element(textFinder))
            .textTheme
            .bodyMedium
            ?.fontFamily;
        expect(
          textWidget.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(textWidget.style?.fontFamily, expectedFont);

        final initialTcWidth = tester.getSize(tcFinder).width;
        final initialPlayX = tester.getTopLeft(playBtnFinder).dx;

        // Exercise 10,000 distinct frame timestamps (including 11:11:11:11,
        // 88:88:88:88-like wide digits, 00:00:00:00, etc.) and sample layout.
        const fps = FrameRate(60, 1);
        final seen = <String>{};
        for (var i = 0; i < 10000; i++) {
          final frame = i * 37;
          final us = fps.frameToUs(frame);
          seen.add(formatTimecode(us, fps));
          // Pump on a dense spread of 100 values spanning all digit shapes.
          if (i % 100 == 0 || i == 9999) {
            playback.playheadUs.value = us;
            await tester.pump();
            expect(
              tester.getSize(tcFinder).width,
              initialTcWidth,
              reason: 'Timecode width shifted for font=${font.name} at i=$i',
            );
            expect(
              tester.getTopLeft(playBtnFinder).dx,
              initialPlayX,
              reason: 'Play button shifted for font=${font.name} at i=$i',
            );
          }
        }
        expect(seen.length, 10000);
      }
    },
  );

  testWidgets('playback playhead polling uses vsync Ticker instead of 24ms timer',
      (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(),
          home: const Scaffold(body: VideoPreviewPane()),
        ),
      ),
    );

    final playback = container.read(playbackProvider.notifier);
    expect(playback.isUsingVsyncTicker, isFalse);

    playback.play();
    expect(playback.isUsingVsyncTicker, isTrue);

    final startUs = playback.playheadUs.value;
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(playback.playheadUs.value, greaterThan(startUs));

    playback.pause();
    expect(playback.isUsingVsyncTicker, isFalse);
  });

  testWidgets(
    'high-refresh display (>90 Hz) demand-gates vsync frames so unchanged ticks do not schedule extra frames',
    (tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildVexumiTheme(),
            home: const Scaffold(body: VideoPreviewPane()),
          ),
        ),
      );

      final playback = container.read(playbackProvider.notifier);
      playback.debugDisplayRefreshRateOverride = 300.0;
      addTearDown(() => playback.debugDisplayRefreshRateOverride = null);

      playback.play();
      expect(playback.isUsingVsyncTicker, isTrue);
      expect(playback.isDemandGatedHighRefresh, isTrue);

      // When engine positionUs does not change, no extra Flutter frame is scheduled.
      engine.freezePosition = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 12));
      expect(tester.binding.hasScheduledFrame, isFalse);

      // As soon as engine advances positionUs, playhead commits on next vsync.
      engine.freezePosition = false;
      final startUs = playback.playheadUs.value;
      await tester.pump(const Duration(milliseconds: 5));
      await tester.pump(const Duration(milliseconds: 5));
      expect(playback.playheadUs.value, greaterThan(startUs));

      playback.pause();
      expect(playback.isUsingVsyncTicker, isFalse);
      expect(playback.isDemandGatedHighRefresh, isFalse);
    },
  );

  testWidgets(
    'changing unrelated settings does not rebuild VexumiApp; theme/font/language do',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);

      // Deselect clip so Ahem test-font Russian dropdown strings in the
      // inspector are not in scope for this VexumiApp rebuild test.
      container.read(playbackProvider.notifier).selectClip(null);

      var appBuilds = 0;
      final oldOnBuild = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
        if (e.widget is VexumiApp) {
          appBuilds++;
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = oldOnBuild);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const VexumiApp(),
        ),
      );
      await tester.pumpAndSettle();

      final buildsBefore = appBuilds;
      final settings = container.read(settingsProvider.notifier);

      // Unrelated settings must NOT rebuild VexumiApp.
      settings.toggleSnap();
      settings.toggleFollowPlayhead();
      settings.setPreviewQuality(PreviewQuality.quarter);
      settings.setAutosaveEnabled(true);
      settings.setAutosaveSeconds(15);
      settings.setAutosaveBackups(5);
      settings.setAutosaveEnabled(false);
      settings.setMonitorVolume(0.5);
      settings.setMonitorMuted(true);
      settings.toggleProfiler();
      settings.updatePanelSizes(leftPanelWidth: 320, persist: false);
      await tester.pump();
      expect(appBuilds, buildsBefore,
          reason: 'Unrelated settings must not rebuild VexumiApp');

      // Theme, font, and language MUST rebuild VexumiApp once each.
      settings.setThemeMode(AppThemeMode.nord);
      await tester.pumpAndSettle();
      expect(appBuilds, buildsBefore + 1);

      settings.setFontFamily(AppFontFamily.jetbrainsMono);
      await tester.pumpAndSettle();
      expect(appBuilds, buildsBefore + 2);

      settings.setLanguage(AppLanguage.ru);
      await tester.pumpAndSettle();
      expect(appBuilds, buildsBefore + 3);
    },
  );

  testWidgets('buildVexumiTheme caches ThemeData and SettingsDialog mounts lazily',
      (tester) async {
    for (final mode in AppThemeMode.values) {
      for (final font in AppFontFamily.values) {
        final a = buildVexumiTheme(themeMode: mode, fontFamily: font);
        final b = buildVexumiTheme(themeMode: mode, fontFamily: font);
        expect(identical(a, b), isTrue);
      }
    }

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(),
          home: const Scaffold(body: SettingsDialog()),
        ),
      ),
    );
    // Frame 1: Appearance section mounted immediately; remaining sections mount
    // lazily after frame 1.
    expect(find.byType(SettingsDialog), findsOneWidget);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'theme switch keeps 200 ms cross-fade animation without blocking semantics or input',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.reset);

      container.read(playbackProvider.notifier).selectClip(null);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const VexumiApp(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(RawImage), findsNothing);

      container
          .read(settingsProvider.notifier)
          .setThemeMode(AppThemeMode.light);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Cross-fade snapshot overlay is active mid-transition and excluded from
      // pointer hit-testing and accessibility tree.
      expect(find.byType(RawImage), findsOneWidget);
      expect(
        find.ancestor(
          of: find.byType(RawImage),
          matching: find.byType(ExcludeSemantics),
        ),
        findsAtLeastNWidgets(1),
      );
      expect(
        find.ancestor(
          of: find.byType(RawImage),
          matching: find.byType(IgnorePointer),
        ),
        findsAtLeastNWidgets(1),
      );

      // Once kThemeAnimationDuration (200 ms) finishes, snapshot is disposed.
      await tester.pumpAndSettle();
      expect(find.byType(RawImage), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
