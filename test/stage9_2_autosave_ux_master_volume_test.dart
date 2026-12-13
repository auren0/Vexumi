import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/domain/models/track.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/common/audio_volume_control.dart';
import 'package:vexumi/ui/widgets/inspector/properties_panel.dart';
import 'package:vexumi/ui/widgets/timeline/timeline_panel.dart';
import 'package:vexumi/ui/shell/editor_workspace.dart';

class _MemoryRepo extends ProjectRepository {
  _MemoryRepo(super.cache);

  final writes = <VideoProject>[];
  final recoveries = <VideoProject>[];
  Completer<void>? nextWrite;
  bool fail = false;
  int concurrent = 0;
  int peakConcurrent = 0;

  @override
  Future<VideoProject> saveProject(VideoProject project, String path) async {
    concurrent++;
    if (concurrent > peakConcurrent) peakConcurrent = concurrent;
    final gate = nextWrite;
    nextWrite = null;
    try {
      if (gate != null) await gate.future;
      if (fail) throw const FileSystemException('Locked project');
      final saved = project.copyWith(filePath: path);
      writes.add(saved);
      return saved;
    } finally {
      concurrent--;
    }
  }

  @override
  Future<void> writeAutosave(VideoProject project) async =>
      recoveries.add(project);

  @override
  Future<void> clearRecoveryFor(String id) async {}

  @override
  Future<void> markSessionActive() async {}

  @override
  Future<RecoveryCandidate?> checkCrashRecoveryCandidate() async => null;
}

class _GainEngine extends EngineController {
  _GainEngine()
    : super(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

  final master = <double>[];
  final monitor = <double>[];

  @override
  bool get isNativeReady => false;

  @override
  void setAudioGain(double gain, {bool monitor = false}) {
    (monitor ? this.monitor : master).add(gain);
  }
}

void main() {
  late Directory directory;
  late SqliteCacheService cache;
  late _MemoryRepo repo;
  late ProviderContainer container;
  late _GainEngine engine;
  late ProjectNotifier project;
  late SettingsNotifier settings;
  late AppStrings strings;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('vexumi-stage9_2-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    cache.saveSetting('language', 'ru');
    repo = _MemoryRepo(cache);
    engine = _GainEngine();
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(repo),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    project = container.read(projectProvider.notifier);
    settings = container.read(settingsProvider.notifier);
    strings = AppStrings(AppLanguage.ru);
  });

  tearDown(() async {
    container.dispose();
    engine.dispose();
    cache.dispose();
    directory.deleteSync(recursive: true);
  });

  ProjectState current() => container.read(projectProvider);

  Future<void> namedProject(WidgetTester tester) async {
    project.newProject(name: 'Original', asDraft: true);
    final saving = project.saveProject(
      saveAsPath: p.join(directory.path, 'original.vxproj'),
    );
    await tester.pump();
    expect(await saving, isTrue);
    repo.writes.clear();
    await tester.pump();
  }

  testWidgets(
    'default cadence persists, continuous editing meets deadline, and disabling stops saves',
    (tester) async {
      await namedProject(tester);
      expect(container.read(settingsProvider).autosaveSeconds, 30);
      settings.setAutosaveSeconds(15);
      settings.setAutosaveBackups(5);
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 14));
      expect(repo.writes, isEmpty);
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 14));
      expect(repo.writes, isEmpty);
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 2));
      expect(repo.writes.single.tracks.length, 7);
      expect(current().isDirty, isFalse);
      expect(current().canUndo, isTrue);
      expect(current().lastAutosaveAt, isNotNull);
      expect(current().autosaveStatus, AutosaveStatus.saved);
      settings.setAutosaveEnabled(false);
      project.undo();
      await tester.pump(const Duration(minutes: 20));
      expect(repo.writes, hasLength(1));
      expect(current().canRedo, isTrue);
      expect(current().isDirty, isTrue);
      settings.reloadFromCache();
      final restored = container.read(settingsProvider);
      expect(restored.autosaveEnabled, isFalse);
      expect(restored.autosaveSeconds, 15);
      expect(restored.autosaveBackups, 5);
    },
  );

  testWidgets(
    'a fileless project checkpoints without a dirty or path reset, then Save As retires it',
    (tester) async {
      project.newProject(asDraft: true);
      project.addTextClip(content: 'Draft');
      final playback = container.read(playbackProvider.notifier);
      final selected = container.read(playbackProvider).selectedClipId;
      playback.seekUs(200000);
      final playhead = playback.playheadUs.value;
      await tester.pump(const Duration(seconds: 30));
      expect(
        repo.recoveries.single.clips.single.name,
        current().project.clips.single.name,
      );
      expect(repo.writes, isEmpty);
      expect(current().project.filePath, isNull);
      expect(current().isDirty, isTrue);
      expect(current().autosaveStatus, AutosaveStatus.draft);
      expect(container.read(playbackProvider).selectedClipId, selected);
      expect(playback.playheadUs.value, playhead);
      final path = p.join(directory.path, 'draft.vxproj');
      expect(await project.saveProject(saveAsPath: path), isTrue);
      project.undo();
      expect(current().project.filePath, path);
      expect(current().canRedo, isTrue);
      project.redo();
      await tester.pump(const Duration(seconds: 30));
      expect(current().isDirty, isFalse);
      expect(repo.writes, hasLength(2));
      expect(repo.recoveries, hasLength(1));
    },
  );

  testWidgets(
    'queued writes serialize revisions and discard stale session requests',
    (tester) async {
      await namedProject(tester);
      settings.setAutosaveSeconds(15);
      final first = Completer<void>();
      repo.nextWrite = first;
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 15));
      expect(current().autosaveStatus, AutosaveStatus.writing);
      project.addTrack(TrackKind.audio);
      first.complete();
      await tester.pump();
      expect(repo.writes.single.tracks, hasLength(5));
      expect(current().project.tracks, hasLength(6));
      expect(current().isDirty, isTrue);
      await tester.pump(const Duration(seconds: 15));
      expect(current().isDirty, isFalse);
      expect(repo.writes.last.tracks, hasLength(6));

      final inFlight = Completer<void>();
      repo.nextWrite = inFlight;
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 15));
      final stale = project.saveProject(
        saveAsPath: p.join(directory.path, 'stale.vxproj'),
      );
      project.newProject(name: 'Second', asDraft: true);
      project.setMasterVolume(0.25, muted: false);
      final currentSave = project.saveProject(
        saveAsPath: p.join(directory.path, 'second.vxproj'),
      );
      inFlight.complete();
      expect(await stale, isFalse);
      expect(await currentSave, isTrue);
      expect(repo.peakConcurrent, 1);
      expect(current().project.name, 'Second');
      expect(current().project.masterVolume, 0.25);
      expect(
        repo.writes.map((p) => p.filePath),
        isNot(contains(endsWith('stale.vxproj'))),
      );
    },
  );

  testWidgets(
    'failed autosave checkpoints the revision and remains dirty until Ctrl+S succeeds',
    (tester) async {
      await namedProject(tester);
      repo.fail = true;
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 30));
      expect(current().autosaveStatus, AutosaveStatus.failed);
      expect(current().isDirty, isTrue);
      expect(repo.recoveries, hasLength(1));
      repo.fail = false;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: EditorWorkspace()),
        ),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(current().isDirty, isFalse);
      expect(current().canUndo, isTrue);
      expect(repo.writes, hasLength(1));
    },
  );

  test('atomic replacement preserves the original on interrupted Windows write and recovers the latest draft', () async {
    final persistent = ProjectRepository(cache);
    final target = p.join(directory.path, 'project.vxproj');
    final original = await persistent.saveProject(
      VideoProject.createDefault(id: 'persist', name: 'Committed'),
      target,
    );
    final abandoned = await Directory(
      p.join(directory.path, '.vexumi-write-interrupted'),
    ).create();
    await File(p.join(abandoned.path, 'project.tmp'))
        .writeAsString('{"incomplete"');
    expect((await persistent.loadProject(target)).name, 'Committed');
    await persistent.markSessionActive();
    await persistent.writeAutosave(original.copyWith(name: 'Last edit'));
    if (Platform.isWindows) {
      final kernel = DynamicLibrary.open('kernel32.dll');
      final open = kernel
          .lookupFunction<
            IntPtr Function(
              Pointer<Utf16>,
              Uint32,
              Uint32,
              Pointer<Void>,
              Uint32,
              Uint32,
              IntPtr,
            ),
            int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
          >('CreateFileW');
      final close = kernel
          .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
            'CloseHandle',
          );
      final nativePath = target.toNativeUtf16();
      final lock = open(nativePath, 0x80000000, 0x1, nullptr, 3, 0, 0);
      malloc.free(nativePath);
      expect(lock, isNot(-1));
      try {
        await expectLater(
          persistent.saveProject(original.copyWith(name: 'Failed'), target),
          throwsA(isA<FileSystemException>()),
        );
        expect((await persistent.loadProject(target)).name, 'Committed');
      } finally {
        close(lock);
      }
    }
    final recovery = await persistent.checkCrashRecoveryCandidate();
    expect(recovery?.project.name, 'Last edit');
    expect(recovery?.project.filePath, target);
    await persistent.saveProject(recovery!.project, target);
    expect((await persistent.loadProject(target)).name, 'Last edit');
    expect(await persistent.checkCrashRecoveryCandidate(), isNull);
    await persistent.clearSessionActive();
    expect(await persistent.checkCrashRecoveryCandidate(), isNull);
  });

  test('shutdown retains an unsaved draft and the next session restores it', () async {
    final persistent = ProjectRepository(cache);
    final first = ProviderContainer(overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(persistent),
      engineControllerProvider.overrideWithValue(engine),
    ]);
    addTearDown(first.dispose);
    final firstProject = first.read(projectProvider.notifier);
    await firstProject.initializeApp();
    firstProject.newProject(name: 'Retained draft', asDraft: true);
    firstProject.setMasterVolume(0.5, muted: false);
    expect(await firstProject.prepareForShutdown(), isTrue);
    expect(first.read(projectProvider).isDirty, isTrue);
    expect(first.read(projectProvider).project.filePath, isNull);

    final restored = ProviderContainer(overrides: [
      sqliteCacheProvider.overrideWithValue(cache),
      projectRepositoryProvider.overrideWithValue(persistent),
      engineControllerProvider.overrideWithValue(engine),
    ]);
    addTearDown(restored.dispose);
    final restoredProject = restored.read(projectProvider.notifier);
    await restoredProject.initializeApp();
    expect(restored.read(projectProvider).recoveryCandidate, isNotNull);
    restoredProject.restoreRecovery();
    final state = restored.read(projectProvider);
    expect(state.project.name, 'Retained draft');
    expect(state.project.masterVolume, 0.5);
    expect(state.project.filePath, isNull);
    expect(state.isDirty, isTrue);
    expect(await restoredProject.saveProject(
        saveAsPath: p.join(directory.path, 'restored.vxproj')), isTrue);
    expect(await restoredProject.prepareForShutdown(), isTrue);
    expect(await persistent.checkCrashRecoveryCandidate(), isNull);
  });

  test(
    'saved backup retention is bounded and older files restore with unity gain',
    () async {
      final persistent = ProjectRepository(cache);
      settings.setAutosaveBackups(2);
      final target = p.join(directory.path, 'limit.vxproj');
      var snapshot = VideoProject.createDefault(id: 'limit');
      for (var i = 0; i < 5; i++) {
        snapshot = await persistent.saveProject(
          snapshot.copyWith(name: 'v$i'),
          target,
        );
      }
      final backups = Directory(
        p.join(p.dirname(cache.autosavePath()), 'project_backups', 'project'),
      );
      expect(
        await backups.list(recursive: true).where((e) => e is File).length,
        2,
      );
      expect(VideoProject.fromJson({'id': 'legacy'}).masterGain, 1);
      snapshot = await persistent.saveProject(
        snapshot.copyWith(masterVolume: 0.25, masterMuted: true),
        target,
      );
      final loaded = await persistent.loadProject(target);
      expect(loaded.masterVolume, snapshot.masterVolume);
      expect(loaded.masterMuted, isTrue);
      expect(jsonDecode(loaded.toEngineTimelineJson())['masterGain'], 0);
    },
  );

  testWidgets(
    'vertical wheel stays in both track areas at either end, while the ruler zooms',
    (tester) async {
      settings.setAutosaveEnabled(false);
      for (var i = 0; i < 14; i++) {
        project.addTrack(TrackKind.audio);
      }
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: TimelinePanel(isCompact: false)),
          ),
        ),
      );
      final views = tester.widgetList<ListView>(find.byType(ListView)).toList();
      final headers = views.first.controller!;
      final lanes = views.last.controller!;
      final ruler = tester.getRect(
        find.byKey(const ValueKey('timeline_ruler')),
      );
      final lanePoint = Offset(ruler.left + 130, ruler.bottom + 60);
      final headerPoint = Offset(ruler.left - 50, lanePoint.dy);
      final playback = container.read(playbackProvider);
      final extent = views.last.itemExtent;
      Future<void> wheel(Offset at, double dy) async {
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: at,
            kind: PointerDeviceKind.mouse,
            scrollDelta: Offset(0, dy),
          ),
        );
        await tester.pump();
      }

      await wheel(headerPoint, 88);
      expect(lanes.offset, 88);
      expect(headers.offset, lanes.offset);
      await wheel(lanePoint, 1800);
      expect(lanes.offset, lanes.position.maxScrollExtent);
      await wheel(lanePoint, 1800);
      await wheel(headerPoint, 1800);
      await wheel(lanePoint, -1800);
      await wheel(lanePoint, -1800);
      await wheel(headerPoint, -1800);
      expect(lanes.offset, 0);
      expect(
        container.read(playbackProvider).zoomPxPerSec,
        playback.zoomPxPerSec,
      );
      expect(
        tester.widgetList<ListView>(find.byType(ListView)).last.itemExtent,
        extent,
      );
      await wheel(Offset(lanePoint.dx, ruler.center.dy), -100);
      expect(
        container.read(playbackProvider).zoomPxPerSec,
        greaterThan(playback.zoomPxPerSec),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'properties at 220px keep themed headings and toggle from the entire row',
    (tester) async {
      settings.setAutosaveEnabled(false);
      final clip = TimelineClip(
        id: 'video',
        trackId: 'v1',
        kind: ClipKind.video,
        name: 'Video',
        timelineStartUs: 0,
        durationUs: 1000000,
      );
      project.applyEditorCommand(AddClipCommand(clip));
      container.read(playbackProvider.notifier).selectClip(clip.id);
      for (final mode in AppThemeMode.values) {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildVexumiTheme(themeMode: mode),
              home: const Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(width: 220, child: PropertiesPanel()),
                ),
              ),
            ),
          ),
        );
        final transform = find.text(strings.transform);
        final transformText = tester.widget<Text>(transform);
        expect(transformText.style!.fontSize, 14);
        final grayscale = find.text(strings.grayscale);
        await tester.scrollUntilVisible(grayscale, 220);
        await tester.pumpAndSettle();
        final row = find.ancestor(
          of: grayscale,
          matching: find.byType(ListTile),
        );
        expect(tester.getSize(row).height, greaterThanOrEqualTo(44));
        final control = find.descendant(of: row, matching: find.byType(Switch));
        final scaled = tester.widgetList<Transform>(
          find.ancestor(of: control, matching: find.byType(Transform)),
        );
        expect(
          scaled.any(
            (t) =>
                (t.transform.storage[0] - 36 / 52).abs() < 0.001 &&
                (t.transform.storage[5] - 20 / 32).abs() < 0.001,
          ),
          isTrue,
        );
        final before = current().project.clips.single.effects.grayscale;
        await tester.tap(grayscale);
        await tester.pumpAndSettle();
        expect(
          current().project.clips.single.effects.grayscale,
          before == 0 ? 1 : 0,
        );
        expect(tester.takeException(), isNull, reason: mode.name);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'one master slider gesture is undoable, and monitor is independent',
    (tester) async {
      settings.setAutosaveEnabled(false);
      final json = current().project.toEngineTimelineJson();
      settings.setMonitorVolume(0.5);
      settings.setMonitorMuted(true);
      settings.reloadFromCache();
      expect(container.read(settingsProvider).monitorVolume, 0.5);
      expect(container.read(settingsProvider).monitorMuted, isTrue);
      expect(engine.monitor, [0.5, 0]);
      expect(current().isDirty, isFalse);
      expect(current().project.toEngineTimelineJson(), json);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  final model = ref.watch(projectProvider).project;
                  return AudioVolumeControl(
                    strings: strings,
                    label: strings.masterVolume,
                    muted: model.masterMuted,
                    volume: model.masterVolume,
                    onPreview: (value) => project.previewMasterVolume(
                      value,
                      muted: model.masterMuted,
                    ),
                    onCommit: (value) => project.setMasterVolume(
                      value,
                      muted: model.masterMuted,
                    ),
                    onMute: (muted) => project.setMasterVolume(
                      model.masterVolume,
                      muted: muted,
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      final slider = find.byType(Slider);
      final gesture = await tester.startGesture(tester.getCenter(slider));
      await gesture.moveBy(const Offset(-80, 0));
      await gesture.moveBy(const Offset(-40, 0));
      await gesture.moveBy(const Offset(-45, 0));
      await tester.pump();
      expect(engine.master, isNotEmpty);
      expect(current().isDirty, isFalse);
      await gesture.up();
      await tester.pump();
      final gain = current().project.masterGain;
      expect(gain, inExclusiveRange(0, 1));
      project.undo();
      expect(current().project.masterGain, 1);
      expect(current().canUndo, isFalse);
      project.redo();
      expect(current().project.masterGain, gain);
      project.setMasterVolume(gain, muted: true);
      expect(current().project.masterGain, 0);
      expect(engine.master.last, 0);
      project.undo();
      expect(current().project.masterGain, gain);
      expect(engine.master.last, gain);
    },
  );
}
