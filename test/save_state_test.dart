import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/commands/editor_command.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/project.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class _PendingRecoveryRepository extends ProjectRepository {
  _PendingRecoveryRepository(super.cache, this.candidate);

  final RecoveryCandidate candidate;
  bool cleared = false;

  @override
  Future<RecoveryCandidate?> checkCrashRecoveryCandidate() async => candidate;

  @override
  Future<void> clearSessionActive() async {
    cleared = true;
  }

  @override
  Future<void> markSessionActive() async {}
}

class _ControllableRepository extends ProjectRepository {
  _ControllableRepository(super.cache);

  bool delayNextSave = false;
  bool failNextSave = false;
  Completer<void>? pendingSave;

  @override
  Future<VideoProject> saveProject(VideoProject project, String filePath) async {
    if (failNextSave) {
      failNextSave = false;
      throw const FileSystemException('Disk is full (test)');
    }
    if (delayNextSave) {
      delayNextSave = false;
      pendingSave = Completer<void>();
      await pendingSave!.future;
    }
    final now = DateTime.now().toIso8601String();
    final saved = project.copyWith(filePath: filePath, updatedAtIso: now);
    await File(filePath).parent.create(recursive: true);
    await File(filePath).writeAsString('{}', flush: true);
    return saved;
  }
}

void main() {
  late Directory tmp;
  late SqliteCacheService cache;
  late _ControllableRepository repo;
  late ProviderContainer container;
  late EngineController engine;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vexumi_save_state_');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmp.path);
    repo = _ControllableRepository(cache);
    engine = EngineController(
      initialWidth: 320,
      initialHeight: 180,
      cacheBudgetMb: 32,
    );
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(repo),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    engine.dispose();
    cache.dispose();
    try {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    } catch (_) {
      // Windows may keep SQLite handles open briefly; temp cleanup is best-effort.
    }
  });

  TimelineClip clip(String id) => TimelineClip(
        id: id,
        trackId: 'v1',
        kind: ClipKind.text,
        name: id,
        timelineStartUs: 0,
        durationUs: 1000000,
        textData: const ClipTextData(content: 'A'),
      );

  test('edits during async save are preserved and keep dirty flag', () async {
    final notifier = container.read(projectProvider.notifier);
    notifier.newProject(name: 'Save test');
    // Let the initial unawaited persistence finish.
    await Future<void>.delayed(Duration.zero);

    notifier.applyEditorCommand(AddClipCommand(clip('first')));
    expect(container.read(projectProvider).isDirty, isTrue);

    repo.delayNextSave = true;
    final saveFuture = notifier.saveProject();
    while (repo.pendingSave == null) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }

    // The user keeps editing while the file is being written.
    notifier.applyEditorCommand(AddClipCommand(clip('second')));
    repo.pendingSave!.complete();
    final ok = await saveFuture;

    final state = container.read(projectProvider);
    expect(ok, isTrue);
    expect(state.project.clips.map((c) => c.id), containsAll(['first', 'second']));
    expect(state.isDirty, isTrue,
        reason: 'edits after the save snapshot are still unsaved');

    // A second save with no concurrent edits clears the indicator.
    final ok2 = await notifier.saveProject();
    final state2 = container.read(projectProvider);
    expect(ok2, isTrue);
    expect(state2.isDirty, isFalse);
  });

  test('failed save keeps dirty state and exposes an error', () async {
    final notifier = container.read(projectProvider.notifier);
    notifier.newProject(name: 'Fail test');
    await Future<void>.delayed(Duration.zero);
    notifier.applyEditorCommand(AddClipCommand(clip('first')));

    repo.failNextSave = true;
    final ok = await notifier.saveProject();

    final state = container.read(projectProvider);
    expect(ok, isFalse);
    expect(state.isDirty, isTrue);
    expect(state.errorBanner, contains('Disk is full'));
  });

  test('Save As updates the current project path', () async {
    final notifier = container.read(projectProvider.notifier);
    notifier.newProject(name: 'Save As test');
    await Future<void>.delayed(Duration.zero);
    notifier.applyEditorCommand(AddClipCommand(clip('first')));

    final target = '${tmp.path}${Platform.pathSeparator}Desktop Copy.vxproj';
    expect(await notifier.saveProject(saveAsPath: target), isTrue);
    final state = container.read(projectProvider);
    expect(state.project.filePath, target);
    expect(state.isDirty, isFalse);
    expect(File(target).existsSync(), isTrue);
  });

  test('closing while the recovery prompt is open keeps the only backup',
      () async {
    final candidate = RecoveryCandidate(
      project: VideoProject.createDefault(id: 'recovered', name: 'Recovered'),
      backupModifiedAt: DateTime.now(),
    );
    final recoveryRepo = _PendingRecoveryRepository(cache, candidate);
    final recoveryContainer = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        projectRepositoryProvider.overrideWithValue(recoveryRepo),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    addTearDown(recoveryContainer.dispose);
    await recoveryContainer.read(projectProvider.notifier).initializeApp();
    expect(recoveryContainer.read(projectProvider).recoveryCandidate, isNotNull);

    await recoveryContainer.read(projectProvider.notifier).prepareForShutdown();
    expect(recoveryRepo.cleared, isFalse,
        reason: 'an undecided recovery backup must survive app close');
  });

  test('prepareForShutdown saves and clears the crash marker', () async {
    final notifier = container.read(projectProvider.notifier);
    notifier.newProject(name: 'Shutdown test');
    await Future<void>.delayed(Duration.zero);
    notifier.applyEditorCommand(AddClipCommand(clip('first')));

    await repo.markSessionActive();
    await repo.writeAutosave(container.read(projectProvider).project);

    final clean = await notifier.prepareForShutdown();
    expect(clean, isTrue);
    expect(await repo.checkCrashRecoveryCandidate(), isNull);
    expect(File(cache.crashLockPath()).existsSync(), isFalse);
    expect(File(cache.autosavePath()).existsSync(), isFalse);
  });
}
