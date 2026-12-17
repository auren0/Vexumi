import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:flutter/foundation.dart';

import '../domain/models/media_asset.dart';
import '../domain/models/project.dart';
import 'sqlite_cache_service.dart';

/// Information about an autosave file left behind by an unclean shutdown.
@immutable
class RecoveryCandidate {
  const RecoveryCandidate({
    required this.project,
    required this.backupModifiedAt,
    this.savedFileUpdatedAt,
  });

  final VideoProject project;
  final DateTime backupModifiedAt;

  /// Timestamp of the last successful save of the project file, if known.
  final DateTime? savedFileUpdatedAt;

  /// True when the project was saved after the crash backup was written.
  /// Restoring such a backup must never silently overwrite the newer file.
  bool get isOlderThanSavedFile {
    final saved = savedFileUpdatedAt;
    if (saved == null) return false;
    return backupModifiedAt.isBefore(saved);
  }
}

class ProjectRepository {
  ProjectRepository(this._cacheService);

  final SqliteCacheService _cacheService;

  String? _resolveProjectThumbnail(VideoProject project) {
    for (final asset in project.assets) {
      if (asset.thumbnailPath != null &&
          asset.thumbnailPath!.isNotEmpty &&
          File(asset.thumbnailPath!).existsSync()) {
        return asset.thumbnailPath;
      }
      if (asset.type == MediaAssetType.image &&
          asset.filePath.isNotEmpty &&
          File(asset.filePath).existsSync()) {
        return asset.filePath;
      }
    }
    return null;
  }

  Future<VideoProject> saveProject(
    VideoProject project,
    String filePath,
  ) async {
    final nowIso = DateTime.now().toIso8601String();
    final updated = project.copyWith(filePath: filePath, updatedAtIso: nowIso);
    await _persistSnapshot(filePath, updated);
    // Updating recent_projects is auxiliary cache metadata. A cache failure
    // must never mark an already-written .vxproj file as unsaved.
    try {
      _cacheService.recordRecentProject(
        id: updated.id,
        name: updated.name,
        filePath: filePath,
        updatedAtIso: nowIso,
        width: updated.width,
        height: updated.height,
        fpsNum: updated.fps.num,
        fpsDen: updated.fps.den,
        thumbnailPath: _resolveProjectThumbnail(updated),
      );
    } catch (e, st) {
      debugPrint('Failed to update recent_projects on save: $e\n$st');
    }
    return updated;
  }

  Future<VideoProject> loadProject(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('Project file not found', filePath);
    }
    final raw = await file.readAsString();
    final map = jsonDecode(raw) as Map<String, dynamic>;
    final loaded = VideoProject.fromJson(map, filePath: filePath);
    final checkedAssets = await verifyMissingAssets(loaded.assets);
    final result = loaded.copyWith(assets: checkedAssets);
    try {
      _cacheService.recordRecentProject(
        id: result.id,
        name: result.name,
        filePath: filePath,
        updatedAtIso: result.updatedAtIso,
        width: result.width,
        height: result.height,
        fpsNum: result.fps.num,
        fpsDen: result.fps.den,
        thumbnailPath: _resolveProjectThumbnail(result),
      );
    } catch (e, st) {
      debugPrint('Failed to update recent_projects on load: $e\n$st');
    }
    return result;
  }

  Future<void> renameProjectEntry({
    required RecentProjectEntry entry,
    required String newName,
  }) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final file = File(entry.filePath);
    if (await file.exists()) {
      try {
        final raw = await file.readAsString();
        final map = jsonDecode(raw) as Map<String, dynamic>;
        map['name'] = trimmed;
        map['updatedAtIso'] = DateTime.now().toIso8601String();
        await _writeAtomicJson(entry.filePath, map);
      } catch (_) {
        // Still update registry if file cannot be rewritten
      }
    }
    _cacheService.updateRecentProjectName(entry.filePath, trimmed);
  }

  /// Deletes the project entry from the registry and removes only the `.vxproj`
  /// project file if [deleteProjectFile] is true.
  /// Source video, audio, and image files on disk are NEVER deleted.
  Future<void> deleteProjectEntry(
    RecentProjectEntry entry, {
    bool deleteProjectFile = true,
  }) async {
    _cacheService.removeRecentProjectByPath(entry.filePath);
    _cacheService.removeRecentProjectById(entry.id);
    if (deleteProjectFile && entry.filePath.isNotEmpty) {
      final file = File(entry.filePath);
      final lower = entry.filePath.toLowerCase();
      if ((lower.endsWith('.vxproj') || lower.endsWith('.json')) &&
          await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
    }
  }

  Future<VideoProject?> duplicateProjectEntry({
    required RecentProjectEntry entry,
    required String newId,
    required String newName,
  }) async {
    final srcFile = File(entry.filePath);
    if (!await srcFile.exists()) return null;
    try {
      final loaded = await loadProject(entry.filePath);
      final targetPath = _cacheService.defaultProjectFilePath(newId);
      final nowIso = DateTime.now().toIso8601String();
      final duplicated = VideoProject(
        id: newId,
        name: newName,
        schemaVersion: loaded.schemaVersion,
        width: loaded.width,
        height: loaded.height,
        fps: loaded.fps,
        assets: loaded.assets,
        tracks: loaded.tracks,
        clips: loaded.clips,
        markers: loaded.markers,
        masterVolume: loaded.masterVolume,
        masterMuted: loaded.masterMuted,
        filePath: targetPath,
        updatedAtIso: nowIso,
      );
      return await saveProject(duplicated, targetPath);
    } catch (_) {
      return null;
    }
  }

  Future<List<MediaAsset>> verifyMissingAssets(List<MediaAsset> assets) async {
    final out = <MediaAsset>[];
    for (final asset in assets) {
      final exists =
          asset.filePath.isNotEmpty && await File(asset.filePath).exists();
      out.add(asset.copyWith(isMissing: !exists));
    }
    return out;
  }

  Directory get _recoveryDirectory =>
      Directory(p.join(p.dirname(_cacheService.autosavePath()), 'recovery'));

  File _recoveryFile(String id) => File(
    p.join(
      _recoveryDirectory.path,
      '${base64Url.encode(utf8.encode(id))}.vxproj',
    ),
  );

  Future<List<File>> _recoveryFiles() async {
    final legacy = File(_cacheService.autosavePath());
    return [
      if (await legacy.exists()) legacy,
      if (await _recoveryDirectory.exists())
        ...await _recoveryDirectory
            .list()
            .where(
              (entry) => entry is File && p.extension(entry.path) == '.vxproj',
            )
            .cast<File>()
            .toList(),
    ];
  }

  Future<void> writeAutosave(VideoProject project) =>
      _persistSnapshot(_recoveryFile(project.id).path, project, recovery: true);

  Future<void> clearRecoveryFor(String id) async {
    final current = _recoveryFile(id);
    final legacy = File(_cacheService.autosavePath());
    try {
      if (await current.exists()) await current.delete();
      if (!await legacy.exists()) return;
      final data = jsonDecode(await legacy.readAsString());
      if (data is Map && data['id'] == id) await legacy.delete();
    } catch (e) {
      debugPrint('Could not retire recovery snapshot: $e');
    }
  }

  Future<void> markSessionActive() async {
    final lockFile = File(_cacheService.crashLockPath());
    await lockFile.writeAsString(
      jsonEncode({'startedAt': DateTime.now().toIso8601String(), 'pid': pid}),
      flush: true,
    );
  }

  Future<void> clearSessionActive() async {
    final lockFile = File(_cacheService.crashLockPath());
    if (await lockFile.exists()) {
      await lockFile.delete();
    }
    for (final file in await _recoveryFiles()) {
      await file.delete();
    }
  }

  Future<void> finishSession() async {
    if ((await _recoveryFiles()).isEmpty) await clearSessionActive();
  }

  /// Checks for a crash backup that can be restored.
  ///
  /// A recovery is only offered when both the session marker and the autosave
  /// file exist. Read-only: this method never deletes a potentially useful
  /// backup. If the marker exists without an autosave (crash before first
  /// edit), the stale marker is removed and no recovery is offered.
  Future<RecoveryCandidate?> checkCrashRecoveryCandidate() async {
    final lockFile = File(_cacheService.crashLockPath());
    if (!await lockFile.exists()) return null;
    final files = await _recoveryFiles();
    if (files.isEmpty) {
      // Nothing to restore; do not keep a marker that would suppress future
      // crash detection for this session.
      try {
        await lockFile.delete();
      } catch (_) {}
      return null;
    }
    RecoveryCandidate? newest;
    for (final file in files) {
      final candidate = await _readRecovery(file);
      if (candidate != null &&
          (newest == null ||
              candidate.backupModifiedAt.isAfter(newest.backupModifiedAt))) {
        newest = candidate;
      }
    }
    return newest;
  }

  Future<RecoveryCandidate?> _readRecovery(File autoFile) async {
    try {
      final raw = await autoFile.readAsString();
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final sourcePath = map['recoverySourcePath'] as String?;
      final proj = VideoProject.fromJson(map, filePath: sourcePath);
      final checked = await verifyMissingAssets(proj.assets);
      final stat = await autoFile.stat();
      DateTime? savedAt;
      final savedIso = proj.updatedAtIso;
      if (savedIso != null) savedAt = DateTime.tryParse(savedIso);
      var recovered = proj;
      if (sourcePath != null) {
        try {
          final current = jsonDecode(await File(sourcePath).readAsString());
          if (current is Map && current['id'] != proj.id) {
            recovered = proj.copyWith(clearFilePath: true);
          } else if (current is Map) {
            final actualSavedAt = DateTime.tryParse(
              current['updatedAtIso']?.toString() ?? '',
            );
            final writtenAt = DateTime.tryParse(
              map['recoveryWrittenAt']?.toString() ?? '',
            );
            if (actualSavedAt != null &&
                writtenAt != null &&
                !actualSavedAt.isBefore(writtenAt)) {
              return null;
            }
            if (actualSavedAt != null &&
                (savedAt == null || actualSavedAt.isAfter(savedAt))) {
              savedAt = actualSavedAt;
            }
          }
        } on FileSystemException {
          // The source drive can be disconnected while recovery is opened.
        } on FormatException {
          recovered = proj.copyWith(clearFilePath: true);
        }
      }
      return RecoveryCandidate(
        project: recovered.copyWith(assets: checked),
        backupModifiedAt: stat.modified,
        savedFileUpdatedAt: savedAt,
      );
    } catch (_) {
      return null;
    }
  }

  /// Backwards-compatible crash recovery check.
  Future<VideoProject?> checkCrashRecovery() async {
    final candidate = await checkCrashRecoveryCandidate();
    return candidate?.project;
  }

  Future<void> _persistSnapshot(
    String path,
    VideoProject project, {
    bool recovery = false,
  }) {
    // "Immediately" saves after every edit; without a gap between them the
    // few kept versions would all come from the last seconds of editing.
    final backupSpacing =
        _cacheService.getSetting('autosave_enabled') != 'false' &&
            _cacheService.getSetting('autosave_seconds') == '0'
        ? const Duration(seconds: 30)
        : Duration.zero;
    final destination = File(path).absolute.path;
    final limit =
        (int.tryParse(_cacheService.getSetting('autosave_backups') ?? '') ?? 3)
            .clamp(0, 10);
    final backupDirectory = p.join(
      p.dirname(_cacheService.autosavePath()),
      'project_backups',
      recovery ? 'recovery' : 'project',
      base64Url.encode(utf8.encode(project.id)),
    );
    return Isolate.run(
      () => _persistProjectSnapshot(
        destination,
        backupDirectory,
        project,
        limit,
        recovery,
        backupSpacing,
      ),
    );
  }

  static Future<void> _writeAtomicJson(String path, Map<String, dynamic> data) {
    final absolute = File(path).absolute.path;
    return Isolate.run(() => _writeProjectFile(absolute, data));
  }
}

Future<void> _persistProjectSnapshot(
  String path,
  String backupPath,
  VideoProject project,
  int limit,
  bool recovery,
  Duration backupSpacing,
) async {
  final directory = Directory(backupPath);
  try {
    final source = File(path);
    if (limit > 0 &&
        await source.exists() &&
        await _isBackupDue(directory, source, backupSpacing)) {
      final raw = await source.readAsString();
      final previous = jsonDecode(raw);
      if (previous is Map<String, dynamic> && previous['id'] == project.id) {
        final version = (await source.lastModified()).microsecondsSinceEpoch;
        final backup = File(p.join(directory.path, '$version.vxproj'));
        if (!await backup.exists()) {
          await _writeProjectFile(backup.path, previous);
        }
      }
    }
    if (await directory.exists()) {
      final backups =
          await directory
                .list()
                .where(
                  (entry) =>
                      entry is File && p.extension(entry.path) == '.vxproj',
                )
                .cast<File>()
                .toList()
            ..sort((a, b) => b.path.compareTo(a.path));
      for (final backup in backups.skip(limit)) {
        await backup.delete();
      }
    }
  } catch (error) {
    debugPrint('Could not rotate project backups: $error');
  }
  final data = project.toJson();
  if (recovery) {
    data['recoverySourcePath'] = project.filePath;
    data['recoveryWrittenAt'] = DateTime.now().toUtc().toIso8601String();
  }
  await _writeProjectFile(path, data);
}

/// Whether [source] is at least [spacing] newer than the latest backup, whose
/// file name is the modification time of the version it holds.
Future<bool> _isBackupDue(
  Directory directory,
  File source,
  Duration spacing,
) async {
  if (spacing == Duration.zero || !await directory.exists()) return true;
  var newest = 0;
  await for (final entry in directory.list()) {
    final version = int.tryParse(p.basenameWithoutExtension(entry.path)) ?? 0;
    if (version > newest) newest = version;
  }
  final age = (await source.lastModified()).microsecondsSinceEpoch - newest;
  return age >= spacing.inMicroseconds;
}

Future<void> _writeProjectFile(
  String destination,
  Map<String, dynamic> data,
) async {
  final parent = File(destination).parent;
  await parent.create(recursive: true);
  final staging = await parent.createTemp('.vexumi-write-');
  final temporary = File(p.join(staging.path, 'project.tmp'));
  try {
    final encoded = const JsonEncoder.withIndent('  ').convert(data);
    await temporary.writeAsString(encoded, flush: true);
    if (Platform.isWindows) {
      _replaceWindowsFile(temporary.path, destination);
    } else {
      await temporary.rename(destination);
    }
  } finally {
    try {
      if (await temporary.exists()) await temporary.delete();
      await staging.delete();
    } on FileSystemException {
      // An abandoned staging file is never treated as a committed project.
    }
  }
}

void _replaceWindowsFile(String source, String destination) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final move = kernel
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
        int Function(Pointer<Utf16>, Pointer<Utf16>, int)
      >('MoveFileExW');
  final lastError = kernel.lookupFunction<Uint32 Function(), int Function()>(
    'GetLastError',
  );
  final from = source.toNativeUtf16();
  final to = destination.toNativeUtf16();
  try {
    const replaceExisting = 0x1;
    const writeThrough = 0x8;
    if (move(from, to, replaceExisting | writeThrough) == 0) {
      final code = lastError();
      throw FileSystemException(
        'Could not replace project file',
        destination,
        OSError('', code),
      );
    }
  } finally {
    malloc.free(from);
    malloc.free(to);
  }
}
