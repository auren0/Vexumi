import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vexumi/ai/secure_credentials_service.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/domain/models/media_asset.dart';
import 'package:vexumi/domain/models/project.dart';

void main() {
  test('ProjectRepository + SqliteCacheService save/load/missing/recovery',
      () async {
    final tmpDir = await Directory.systemTemp.createTemp('vexumi_repo_test_');
    addTearDown(() async {
      try {
        if (tmpDir.existsSync()) {
          await tmpDir.delete(recursive: true);
        }
      } catch (_) {
        // Best-effort cleanup; Windows can hold SQLite handles briefly.
      }
    });

    final cache = SqliteCacheService();
    await cache.init(overrideDirectory: tmpDir.path);
    addTearDown(cache.dispose);

    final repo = ProjectRepository(cache);

    final existingFile = File(p.join(tmpDir.path, 'present.bmp'));
    await existingFile.writeAsBytes(const [0, 1, 2, 3]);

    final project = VideoProject.createDefault(
      id: 'proj-save-1',
      name: 'Persistence Test',
    ).copyWith(
      width: 1280,
      height: 720,
      fps: FrameRate.fps60,
      assets: [
        MediaAsset(
          id: 'a-present',
          name: 'present.bmp',
          filePath: existingFile.path,
          type: MediaAssetType.image,
          durationUs: 3000000,
          hasVideo: true,
        ),
        const MediaAsset(
          id: 'a-missing',
          name: 'missing.mp4',
          filePath: '/nonexistent/path/missing.mp4',
          type: MediaAssetType.video,
          durationUs: 4000000,
          hasVideo: true,
        ),
      ],
      clips: const [
        TimelineClip(
          id: 't-1',
          trackId: 't1',
          kind: ClipKind.text,
          name: 'Title',
          timelineStartUs: 500000,
          durationUs: 2000000,
          textData: ClipTextData(content: 'Hello Vexumi', fontSize: 72),
        ),
      ],
    );

    final projPath = p.join(tmpDir.path, 'demo.vxproj');
    await repo.saveProject(project, projPath);
    final loaded = await repo.loadProject(projPath);

    expect(loaded.name, 'Persistence Test');
    expect(loaded.width, 1280);
    expect(loaded.fps, FrameRate.fps60);
    expect(loaded.clips.length, 1);
    expect(loaded.clips.first.textData?.content, 'Hello Vexumi');

    // Existing vs missing file detection on load
    expect(loaded.assetById('a-present')!.isMissing, false);
    expect(loaded.assetById('a-missing')!.isMissing, true);

    // Recent projects stored in SQLite with metadata & thumbnail
    final recents = cache.getRecentProjects();
    expect(recents.length, 1);
    expect(recents.first.filePath, projPath);
    expect(recents.first.resolutionLabel, '1280×720');
    expect(recents.first.fps.label, '60 fps');
    expect(recents.first.thumbnailPath, existingFile.path);
    expect(recents.first.isMissing, isFalse);

    // Rename project entry updates both file and SQLite record
    await repo.renameProjectEntry(
      entry: recents.first,
      newName: 'Renamed Test',
    );
    final renamedEntry = cache.getRecentProjects().first;
    expect(renamedEntry.name, 'Renamed Test');
    final reloadedAfterRename = await repo.loadProject(projPath);
    expect(reloadedAfterRename.name, 'Renamed Test');

    // Duplicate project entry creates a second project file
    final duplicated = await repo.duplicateProjectEntry(
      entry: renamedEntry,
      newId: 'proj-save-2',
      newName: 'Duplicated Test',
    );
    expect(duplicated, isNotNull);
    expect(duplicated!.name, 'Duplicated Test');
    expect(duplicated.filePath, isNotNull);
    expect(File(duplicated.filePath!).existsSync(), isTrue);
    expect(cache.getRecentProjects().length, 2);

    final duplicatedEntry = cache
        .getRecentProjects()
        .firstWhere((e) => e.id == 'proj-save-2');

    // Delete project entry removes project file & entry, but NEVER deletes source media
    await repo.deleteProjectEntry(duplicatedEntry, deleteProjectFile: true);
    expect(File(duplicatedEntry.filePath).existsSync(), isFalse);
    expect(existingFile.existsSync(), isTrue);
    expect(cache.getRecentProjects().length, 1);

    // Crash recovery detection & clean shutdown clearing
    await repo.markSessionActive();
    await repo.writeAutosave(reloadedAfterRename);
    final recovered = await repo.checkCrashRecovery();
    expect(recovered, isNotNull);
    expect(recovered!.name, 'Renamed Test');
    final candidate = await repo.checkCrashRecoveryCandidate();
    expect(candidate, isNotNull);
    expect(candidate!.project.name, 'Renamed Test');
    expect(candidate.backupModifiedAt.isAfter(DateTime(2000)), isTrue);
    expect(candidate.isOlderThanSavedFile, isFalse);

    // A normal shutdown removes both the marker and the backup, so the next
    // launch must not offer recovery.
    await repo.clearSessionActive();
    expect(await repo.checkCrashRecovery(), isNull);
    expect(await repo.checkCrashRecoveryCandidate(), isNull);

    // A marker without an autosave (crash before the first edit) is stale:
    // no recovery is offered, and the marker is cleaned up.
    await repo.markSessionActive();
    expect(await repo.checkCrashRecoveryCandidate(), isNull);
    expect(File(cache.crashLockPath()).existsSync(), isFalse);

    // A backup older than the last saved project is still returned, but is
    // flagged so the UI can warn before overwriting newer work.
    await repo.markSessionActive();
    final futureSaved = reloadedAfterRename.copyWith(
      updatedAtIso: DateTime.now().add(const Duration(hours: 1)).toIso8601String(),
    );
    await repo.writeAutosave(futureSaved);
    final staleCandidate = await repo.checkCrashRecoveryCandidate();
    expect(staleCandidate, isNotNull);
    expect(staleCandidate!.isOlderThanSavedFile, isTrue);
    // Rejecting/clearing the recovery is an explicit action; the repository
    // must not delete the backup during detection.
    await repo.clearSessionActive();

    // Project Folders CRUD & Safe Deletion (never deletes projects or media files)
    final ytFolder = cache.createProjectFolder(
      id: 'folder-yt',
      name: 'Для YouTube',
    );
    expect(cache.getProjectFolders().length, 1);
    expect(cache.getProjectFolders().first.name, 'Для YouTube');

    cache.renameProjectFolder(ytFolder.id, 'YouTube Highlights');
    expect(cache.getProjectFolders().first.name, 'YouTube Highlights');

    cache.moveProjectToFolder(renamedEntry.id, ytFolder.id);
    expect(cache.getRecentProjects().first.folderId, ytFolder.id);

    // Deleting the folder must keep the project and media file intact and reset folderId to null
    cache.deleteProjectFolder(ytFolder.id);
    expect(cache.getProjectFolders(), isEmpty);
    final afterFolderDelete = cache.getRecentProjects();
    expect(afterFolderDelete.length, 1);
    expect(afterFolderDelete.first.folderId, isNull);
    expect(File(projPath).existsSync(), isTrue);
    expect(existingFile.existsSync(), isTrue);

    // AI Analysis SQLite cache
    cache.saveAiAnalysisCache(
      filePath: existingFile.path,
      transcriptJson: '[{"text":"Привет"}]',
      highlightsJson: '[{"id":"h1"}]',
      scenesJson: '[]',
    );
    final aiCached = cache.getAiAnalysisCache(existingFile.path);
    expect(aiCached, isNotNull);
    expect(aiCached!['transcriptJson'], '[{"text":"Привет"}]');

    // SecureCredentialsService encrypted storage outside project files
    final vault = SecureCredentialsService();
    await vault.init(overrideDirectory: tmpDir.path);
    vault.setSecret('test_api_key', 'sk-vexumi-secret-999');
    expect(vault.hasSecret('test_api_key'), isTrue);
    expect(vault.getSecret('test_api_key'), 'sk-vexumi-secret-999');

    final vaultReloaded = SecureCredentialsService();
    await vaultReloaded.init(overrideDirectory: tmpDir.path);
    expect(vaultReloaded.getSecret('test_api_key'), 'sk-vexumi-secret-999');
  });
}
