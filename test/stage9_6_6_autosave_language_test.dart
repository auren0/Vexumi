import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/domain/models/track.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/shell/settings_screen.dart';

class _Repo extends ProjectRepository {
  _Repo(super.cache);

  final writes = <VideoProject>[];
  final recoveries = <VideoProject>[];
  Completer<void>? nextWrite;
  bool fail = false;
  int attempts = 0;
  int concurrent = 0;
  int peakConcurrent = 0;

  @override
  Future<VideoProject> saveProject(VideoProject project, String path) async {
    attempts++;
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
}

class _Engine extends EngineController {
  _Engine() : super(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

  @override
  bool get isNativeReady => false;
}

void main() {
  late Directory directory;
  late SqliteCacheService cache;
  late _Repo repo;
  late _Engine engine;
  late ProviderContainer container;
  late ProjectNotifier project;
  late SettingsNotifier settings;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('vexumi-immediate-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    repo = _Repo(cache);
    engine = _Engine();
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(repo),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    settings = container.read(settingsProvider.notifier);
    project = container.read(projectProvider.notifier);
  });

  tearDown(() {
    container.dispose();
    engine.dispose();
    cache.dispose();
    directory.deleteSync(recursive: true);
  });

  ProjectState current() => container.read(projectProvider);

  const frame = Duration(milliseconds: 16);

  Future<void> namedProject(WidgetTester tester) async {
    project.newProject(name: 'Original', asDraft: true);
    final saving = project.saveProject(
      saveAsPath: p.join(directory.path, 'original.vxproj'),
    );
    await tester.pump();
    expect(await saving, isTrue);
    settings.setAutosaveSeconds(SettingsState.autosaveImmediately);
    repo.writes.clear();
    repo.attempts = 0;
    await tester.pump();
  }

  group('language', () {
    test('English unless a choice was saved', () {
      expect(container.read(settingsProvider).language, AppLanguage.en);
      for (final language in AppLanguage.values) {
        cache.saveSetting('language', language.name);
        settings.reloadFromCache();
        expect(container.read(settingsProvider).language, language);
      }
    });

    testWidgets('English is listed first, Russian second', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 1600);
      addTearDown(tester.view.reset);
      for (final language in AppLanguage.values) {
        settings.setLanguage(language);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildVexumiTheme(),
              home: const Scaffold(body: SettingsView()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getCenter(find.text('English')).dx,
          lessThan(tester.getCenter(find.text('Русский')).dx),
        );
      }
    });
  });

  group('autosave "Immediately"', () {
    test('is stored and keeps the other choices', () {
      expect(SettingsState.autosaveIntervals, [0, 15, 30, 60, 120, 300, 600]);
      expect(container.read(settingsProvider).autosaveSeconds, 30);
      settings.setAutosaveSeconds(SettingsState.autosaveImmediately);
      settings.reloadFromCache();
      expect(container.read(settingsProvider).autosaveSeconds, 0);
    });

    testWidgets('is offered in RU and EN in all themes', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(700, 1600);
      addTearDown(tester.view.reset);
      settings.setAutosaveSeconds(SettingsState.autosaveImmediately);
      for (final language in AppLanguage.values) {
        settings.setLanguage(language);
        for (final theme in AppThemeMode.values) {
          settings.setThemeMode(theme);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: buildVexumiTheme(themeMode: theme),
                home: const Scaffold(body: SettingsView()),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.text(language == AppLanguage.ru ? 'Сразу' : 'Immediately'),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
      }
    });

    testWidgets('writes once for the changes of one frame', (tester) async {
      await namedProject(tester);
      project.addTrack(TrackKind.audio);
      project.addTrack(TrackKind.audio);
      project.addTrack(TrackKind.audio);
      expect(repo.writes, isEmpty);
      await tester.pump(frame);
      await tester.pump();
      expect(repo.writes.single.tracks, current().project.tracks);
      expect(current().isDirty, isFalse);
      expect(current().autosaveStatus, AutosaveStatus.saved);
      await tester.pump(const Duration(minutes: 5));
      expect(repo.writes, hasLength(1));

      project.undo();
      await tester.pump(frame);
      expect(repo.writes, hasLength(2));
      project.redo();
      await tester.pump(frame);
      expect(repo.writes, hasLength(3));
    });

    testWidgets('a draft goes to the recovery file', (tester) async {
      settings.setAutosaveSeconds(SettingsState.autosaveImmediately);
      project.newProject(asDraft: true);
      project.addTextClip(content: 'Draft');
      await tester.pump(frame);
      expect(repo.recoveries, hasLength(1));
      expect(repo.writes, isEmpty);
      expect(current().autosaveStatus, AutosaveStatus.draft);
      await tester.pump(const Duration(minutes: 1));
      expect(repo.recoveries, hasLength(1));
    });

    testWidgets('never writes during a drag or slider gesture', (tester) async {
      await namedProject(tester);
      project.addTextClip(content: 'Title');
      final id = container.read(playbackProvider).selectedClipId!;
      TimelineClip clip() => current().project.clipById(id)!;
      final before = clip();
      // The gesture starts before the pending write is due.
      project.previewClipTransient(before.copyWith(volume: 0.5));
      for (var i = 0; i < 20; i++) {
        project.previewClipTransient(before.copyWith(volume: 0.5 - i / 100));
        await tester.pump(frame);
      }
      expect(repo.writes, isEmpty);
      project.commitClipUpdate(before, clip());
      await tester.pump(frame);
      expect(repo.writes.single.clipById(id)!.volume, closeTo(0.31, 1e-9));

      // A gesture that ends where it began still releases the waiting write.
      project.addTrack(TrackKind.audio);
      final still = clip();
      project.previewClipTransient(still);
      await tester.pump(const Duration(seconds: 1));
      expect(repo.writes, hasLength(1));
      project.commitClipUpdate(still, still);
      await tester.pump(frame);
      expect(repo.writes, hasLength(2));
    });

    testWidgets('never writes during a keyframe drag', (tester) async {
      await namedProject(tester);
      project.addTextClip(content: 'Title');
      final id = container.read(playbackProvider).selectedClipId!;
      final before = current().project.clipById(id)!;
      expect(project.beginKeyframeGesture(id), isTrue);
      project.updateKeyframeGesture(before.copyWith(volume: 0.4));
      await tester.pump(const Duration(seconds: 1));
      expect(repo.writes, isEmpty);
      project.cancelKeyframeGesture();
      await tester.pump(frame);
      expect(repo.writes.single.clipById(id)!.volume, before.volume);
    });

    testWidgets('changes made during a write go into one more write', (
      tester,
    ) async {
      await namedProject(tester);
      final gate = Completer<void>();
      repo.nextWrite = gate;
      project.addTrack(TrackKind.audio);
      await tester.pump(frame);
      expect(current().autosaveStatus, AutosaveStatus.writing);
      project.addTrack(TrackKind.audio);
      project.addTrack(TrackKind.audio);
      await tester.pump(const Duration(seconds: 1));
      expect(repo.attempts, 1);
      gate.complete();
      await tester.pump();
      await tester.pump(frame);
      expect(repo.writes, hasLength(2));
      expect(repo.writes.last.tracks, current().project.tracks);
      expect(repo.peakConcurrent, 1);
      expect(current().isDirty, isFalse);
    });

    testWidgets('a failed write is not retried every frame', (tester) async {
      await namedProject(tester);
      repo.fail = true;
      project.addTrack(TrackKind.audio);
      await tester.pump(frame);
      await tester.pump(const Duration(seconds: 10));
      expect(repo.attempts, 1);
      expect(current().autosaveStatus, AutosaveStatus.failed);
      expect(repo.recoveries, hasLength(1));
      await tester.pump(const Duration(seconds: 6));
      expect(repo.attempts, 2);
      // A new edit retries at once.
      repo.fail = false;
      project.addTrack(TrackKind.audio);
      await tester.pump(frame);
      expect(repo.writes, hasLength(1));
      expect(current().autosaveStatus, AutosaveStatus.saved);
    });

    test('does not let the backup versions collapse into the last seconds',
        () async {
      final real = ProjectRepository(cache);
      final path = p.join(directory.path, 'project.vxproj');
      List<File> backups() {
        final folder = Directory(
          p.join(p.dirname(cache.autosavePath()), 'project_backups', 'project'),
        );
        return folder.existsSync()
            ? folder.listSync(recursive: true).whereType<File>().toList()
            : <File>[];
      }

      var saved = VideoProject.createDefault(id: 'backup-test');
      Future<void> save(String name) async {
        saved = await real.saveProject(saved.copyWith(name: name), path);
      }

      cache.saveSetting('autosave_seconds', '0');
      for (final name in ['one', 'two', 'three', 'four']) {
        await save(name);
      }
      expect(backups(), hasLength(1));
      // The project file itself is complete and current.
      expect(jsonDecode(File(path).readAsStringSync())['name'], 'four');

      // The other choices keep one version per save, as before.
      cache.saveSetting('autosave_seconds', '30');
      await save('five');
      await save('six');
      expect(backups(), hasLength(3));
    });
  });
}
