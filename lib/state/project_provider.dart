import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../core/time/rational_time.dart';
import '../data/project_repository.dart';
import '../data/sqlite_cache_service.dart';
import '../domain/commands/editor_command.dart';
import '../domain/models/clip.dart';
import '../domain/models/effects.dart';
import '../domain/models/media_asset.dart';
import '../domain/models/project.dart';
import '../domain/models/track.dart';
import '../native/window_drop_service.dart';
import 'app_services_provider.dart';
import 'playback_provider.dart';
import 'settings_provider.dart';

/// Priority hierarchy for competing snap targets within the tie window:
/// playhead (0) > marker (1) > selectedClipEdge (2) > clipEdge (3).
enum SnapTargetKind {
  playhead(0),
  marker(1),
  selectedClipEdge(2),
  clipEdge(3);

  const SnapTargetKind(this.priority);
  final int priority;
}

@immutable
class SnapEvaluation {
  const SnapEvaluation({
    required this.snappedUs,
    this.snapLineUs,
    this.targetKind,
  });

  /// Resulting frame-accurate timestamp (for clip start or handle).
  final int snappedUs;

  /// Exact timestamp of the active magnetic snap guide line, or null if no
  /// snap target engaged.
  final int? snapLineUs;

  /// Winning snap target kind when magnetic snapping engaged.
  final SnapTargetKind? targetKind;

  bool get didSnap => snapLineUs != null;
}

enum AutosaveStatus { idle, waiting, writing, saved, draft, failed }

@immutable
class ProjectState {
  const ProjectState({
    required this.project,
    this.isEditorOpen = false,
    this.canUndo = false,
    this.canRedo = false,
    this.isDirty = false,
    this.isImporting = false,
    this.generatingProxyIds = const {},
    this.recentProjects = const [],
    this.projectFolders = const [],
    this.recoveryCandidate,
    this.errorBanner,
    this.autosaveStatus = AutosaveStatus.idle,
    this.lastAutosaveAt,
  });

  final VideoProject project;
  final bool isEditorOpen;
  final bool canUndo;
  final bool canRedo;
  final bool isDirty;
  final bool isImporting;
  final Set<String> generatingProxyIds;
  final List<RecentProjectEntry> recentProjects;
  final List<ProjectFolderEntry> projectFolders;
  final RecoveryCandidate? recoveryCandidate;
  final String? errorBanner;
  final AutosaveStatus autosaveStatus;
  final DateTime? lastAutosaveAt;

  VideoProject? get recoveryProject => recoveryCandidate?.project;

  ProjectState copyWith({
    VideoProject? project,
    bool? isEditorOpen,
    bool? canUndo,
    bool? canRedo,
    bool? isDirty,
    bool? isImporting,
    Set<String>? generatingProxyIds,
    List<RecentProjectEntry>? recentProjects,
    List<ProjectFolderEntry>? projectFolders,
    RecoveryCandidate? recoveryCandidate,
    bool clearRecovery = false,
    String? errorBanner,
    bool clearError = false,
    AutosaveStatus? autosaveStatus,
    DateTime? lastAutosaveAt,
    bool resetAutosave = false,
  }) {
    return ProjectState(
      project: project ?? this.project,
      isEditorOpen: isEditorOpen ?? this.isEditorOpen,
      canUndo: canUndo ?? this.canUndo,
      canRedo: canRedo ?? this.canRedo,
      isDirty: isDirty ?? this.isDirty,
      isImporting: isImporting ?? this.isImporting,
      generatingProxyIds: generatingProxyIds ?? this.generatingProxyIds,
      recentProjects: recentProjects ?? this.recentProjects,
      projectFolders: projectFolders ?? this.projectFolders,
      recoveryCandidate: clearRecovery
          ? null
          : (recoveryCandidate ?? this.recoveryCandidate),
      errorBanner: clearError ? null : (errorBanner ?? this.errorBanner),
      autosaveStatus: resetAutosave
          ? AutosaveStatus.idle : autosaveStatus ?? this.autosaveStatus,
      lastAutosaveAt: resetAutosave ? null : lastAutosaveAt ?? this.lastAutosaveAt,
    );
  }
}

class ProjectNotifier extends Notifier<ProjectState> {
  static final Random _rng = Random.secure();
  static int _idSeq = 0;

  static String _newId() {
    _idSeq++;
    final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
    final rnd = _rng.nextInt(0x7FFFFFFF).toRadixString(16).padLeft(8, '0');
    return '$ts-$_idSeq-$rnd';
  }

  final CommandHistory _history = CommandHistory();
  Timer? _autosaveTimer;
  Timer? _autosaveDeadline;
  int _recoveryRevision = 0;
  Future<bool>? _shutdown;
  bool _autosaveQueued = false;
  bool _autosaveRetrying = false;
  bool _initialized = false;

  /// A preview drag or slider is showing values that are not committed yet.
  bool _previewActive = false;
  TimelineClip? _previewDragBefore;
  ProjectState? _previewSettled;
  int? _previewSyncFrameId;
  TimelineClip? _pendingPreviewClip;
  TimelineClip? _pendingPreviewBaseline;
  bool _previewSentToEngine = false;

  /// "Immediately" gathers the changes of one frame into one write.
  static const _immediateDelay = Duration(milliseconds: 16);

  /// Pause before "Immediately" retries a failed write (a later edit retries
  /// at once).
  static const _immediateRetryDelay = Duration(seconds: 15);

  /// Monotonic editing revision. Every project mutation increments it.
  int _revision = 0;

  /// Revision captured at the last successful write to the .vxproj file.
  int _savedRevision = 0;

  /// Serializes writes so a second Ctrl+S can never interleave with the first.
  Future<void>? _saveQueue;

  /// Incremented whenever the active project session changes (new/open/close/
  /// restore/dispose). Async background tasks capture this token before
  /// awaiting and discard stale results when the token no longer matches or
  /// the provider has been disposed.
  int _projectSessionToken = 0;
  int _projectOpenRequest = 0;

  /// Active background visual generation tasks (thumbnails/waveforms).
  final Set<Future<void>> _activeVisualTasks = <Future<void>>{};

  /// File path of the last saved project closed via [returnToMainMenu], so
  /// "Return to Editor" can reopen it without retaining the heavy project
  /// object or native resources in RAM while on the Main Menu.
  String? _lastClosedProjectPath;

  @override
  ProjectState build() {
    ref.listen(
      settingsProvider.select((s) => (s.autosaveEnabled, s.autosaveSeconds)),
      (_, _) {
        _cancelAutosaveTimers();
        _scheduleAutosave();
      },
    );
    ref.listen(
      settingsProvider.select((s) => s.previewQuality),
      (_, _) {
        if (state.isEditorOpen) {
          syncPreviewSize();
        }
      },
    );
    ref.onDispose(() {
      _invalidateProjectSession();
    });
    final initial = VideoProject.createDefault(id: _newId());
    return ProjectState(project: initial);
  }

  void _releaseProjectMemory({bool clearLiveImages = false}) {
    ref.read(engineControllerProvider).releaseProjectResources();
    ref.read(playbackProvider.notifier).resetForProjectClose();
    try {
      final imgCache = PaintingBinding.instance.imageCache;
      imgCache.clear();
      if (clearLiveImages) {
        imgCache.clearLiveImages();
      }
    } catch (_) {
      // Headless unit test without WidgetsFlutterBinding.
    }
  }

  bool get _hasUnsavedChanges => _revision != _savedRevision;

  void _bumpRevision() => _revision++;

  void _resetRevisionTracking() {
    _revision = 0;
    _savedRevision = 0;
    _recoveryRevision = 0;
  }

  void _invalidateProjectSession() {
    _projectSessionToken++;
    _autosaveQueued = false;
    _cancelPreviewSync();
    _previewActive = false;
    _previewDragBefore = null;
    _previewSettled = null;
    _previewSentToEngine = false;
    _cancelAutosaveTimers();
  }

  int get sessionToken => _projectSessionToken;

  bool _isSessionValid(int sessionToken, String projectId) {
    return ref.mounted &&
        _projectSessionToken == sessionToken &&
        state.project.id == projectId;
  }

  @visibleForTesting
  Future<void> waitForPendingVisualTasks() async {
    while (_activeVisualTasks.isNotEmpty) {
      await Future.wait(List<Future<void>>.from(_activeVisualTasks));
    }
  }

  Future<void> initializeApp() async {
    if (_initialized) return;
    _initialized = true;
    final cache = ref.read(sqliteCacheProvider);
    await cache.init();
    ref.read(settingsProvider.notifier).reloadFromCache();
    final repo = ref.read(projectRepositoryProvider);
    final recent = cache.getRecentProjects();
    final folders = cache.getProjectFolders();
    final recovery = await repo.checkCrashRecoveryCandidate();
    if (!ref.mounted) return;
    await repo.markSessionActive();
    if (!ref.mounted) return;

    state = state.copyWith(
      recentProjects: recent,
      projectFolders: folders,
      recoveryCandidate: recovery,
    );
    _syncEngine();
  }

  void refreshRecentProjects() {
    final cache = ref.read(sqliteCacheProvider);
    state = state.copyWith(
      recentProjects: cache.getRecentProjects(),
      projectFolders: cache.getProjectFolders(),
    );
  }

  ProjectFolderEntry createFolder(String name) {
    final cache = ref.read(sqliteCacheProvider);
    final created = cache.createProjectFolder(
      id: _newId(),
      name: name.trim(),
    );
    state = state.copyWith(
      projectFolders: cache.getProjectFolders(),
    );
    return created;
  }

  void renameFolder(String folderId, String newName) {
    final cache = ref.read(sqliteCacheProvider);
    cache.renameProjectFolder(folderId, newName);
    state = state.copyWith(
      projectFolders: cache.getProjectFolders(),
    );
  }

  void deleteFolder(String folderId) {
    final cache = ref.read(sqliteCacheProvider);
    cache.deleteProjectFolder(folderId);
    state = state.copyWith(
      projectFolders: cache.getProjectFolders(),
      recentProjects: cache.getRecentProjects(),
    );
  }

  void moveProjectToFolder(String projectId, String? folderId) {
    final cache = ref.read(sqliteCacheProvider);
    cache.moveProjectToFolder(projectId, folderId);
    state = state.copyWith(
      recentProjects: cache.getRecentProjects(),
    );
  }

  Future<void> markCleanShutdown() async {
    await prepareForShutdown();
  }

  Future<bool> prepareForShutdown() => _shutdown ??= _prepareForShutdown();

  Future<bool> _prepareForShutdown() async {
    _cancelAutosaveTimers();
    final token = _projectSessionToken;
    final id = state.project.id;
    return _queueWrite(() async {
      if (!_isSessionValid(token, id)) return false;
      if (state.recoveryCandidate != null) return true;
      final repo = ref.read(projectRepositoryProvider);
      if (_hasUnsavedChanges) {
        await _writeRecovery(token, id);
        if (!_isSessionValid(token, id)) return false;
        final path = state.project.filePath;
        if (path == null) return _recoveryRevision == _revision;
        if (!await _performSave(token, id, targetPath: path) ||
            _hasUnsavedChanges) {
          await _writeRecovery(token, id);
          return false;
        }
      }
      if (!_isSessionValid(token, id) || _hasUnsavedChanges) return false;
      await repo.finishSession();
      return true;
    });
  }

  void restoreRecovery() {
    final rec = state.recoveryProject;
    if (rec == null) return;
    _lastClosedProjectPath = null;
    _invalidateProjectSession();
    _history.clear();
    _resetRevisionTracking();
    _releaseProjectMemory();
    _bumpRevision();
    state = state.copyWith(
      project: state.recoveryCandidate!.isOlderThanSavedFile
          ? rec.copyWith(clearFilePath: true) : rec,
      resetAutosave: true,
      isEditorOpen: true,
      canUndo: false,
      canRedo: false,
      isDirty: _hasUnsavedChanges,
      clearRecovery: true,
    );
    syncPreviewSize();
    _scheduleAutosave();
  }

  Future<void> discardRecovery() async {
    final candidate = state.recoveryCandidate;
    if (candidate == null) return;
    state = state.copyWith(clearRecovery: true);
    await ref.read(projectRepositoryProvider).clearRecoveryFor(candidate.project.id);
  }

  void openEditor() {
    final path = _lastClosedProjectPath;
    _lastClosedProjectPath = null;
    if (path != null && File(path).existsSync()) {
      unawaited(openProject(path));
      return;
    }
    state = state.copyWith(isEditorOpen: true, clearError: true);
    syncPreviewSize();
  }

  Future<void> returnToMainMenu() async {
    ref.read(playbackProvider.notifier).pause();
    if (state.isDirty) {
      final token = _projectSessionToken;
      final id = state.project.id;
      final saved = state.project.filePath != null
          ? await saveProject()
          : await _queueWrite(() => _writeRecovery(token, id));
      if (!saved || !_isSessionValid(token, id)) return;
    }
    final closedPath = state.project.filePath;
    _invalidateProjectSession();
    _history.clear();
    _resetRevisionTracking();
    _lastClosedProjectPath = closedPath;
    _releaseProjectMemory(clearLiveImages: true);
    final recent = ref.read(sqliteCacheProvider).getRecentProjects();
    state = state.copyWith(
      project: VideoProject.createDefault(id: _newId()),
      isEditorOpen: false,
      canUndo: false,
      canRedo: false,
      isDirty: false,
      isImporting: false,
      generatingProxyIds: const {},
      resetAutosave: true,
      recentProjects: recent,
      clearError: true,
    );
  }

  Future<bool> _checkpointBeforeSwitch() async {
    if (!state.isEditorOpen || !_hasUnsavedChanges) return true;
    final token = _projectSessionToken;
    final id = state.project.id;
    return _queueWrite(() async {
      if (!_isSessionValid(token, id)) return false;
      if (!_hasUnsavedChanges || await _writeRecovery(token, id)) return true;
      if (_isSessionValid(token, id)) {
        state = state.copyWith(autosaveStatus: AutosaveStatus.failed);
      }
      return false;
    });
  }

  Future<void> startDraftProject() async {
    final request = ++_projectOpenRequest;
    if (await _checkpointBeforeSwitch() &&
        ref.mounted && request == _projectOpenRequest) {
      newProject(asDraft: true);
    }
  }

  String newProjectId() => _newId();

  Future<bool> openDerivedProject(
    VideoProject variant, {
    required String originalId,
  }) async {
    if (state.project.id != originalId || variant.id == originalId) return false;
    final request = ++_projectOpenRequest;
    final token = _projectSessionToken;
    if (!await _checkpointBeforeSwitch() ||
        !_isSessionValid(token, originalId) || request != _projectOpenRequest) {
      return false;
    }
    final cache = ref.read(sqliteCacheProvider);
    final path = cache.defaultProjectFilePath(variant.id);
    final originalRevision = _revision;
    final saved = await _queueWrite(() async {
      if (!_isSessionValid(token, originalId) || request != _projectOpenRequest) {
        return null;
      }
      try {
        return await ref.read(projectRepositoryProvider).saveProject(variant, path);
      } catch (error) {
        if (_isSessionValid(token, originalId)) setErrorBanner(error.toString());
        return null;
      }
    });
    if (saved == null || !_isSessionValid(token, originalId) ||
        request != _projectOpenRequest) {
      return false;
    }
    // Edits queued concurrently with the variant save still belong to the original.
    if (originalRevision != _revision) {
      if (!await _checkpointBeforeSwitch() ||
          !_isSessionValid(token, originalId) || request != _projectOpenRequest) {
        return false;
      }
    }
    _lastClosedProjectPath = null;
    _invalidateProjectSession();
    _history.clear();
    _resetRevisionTracking();
    _releaseProjectMemory();
    final playback = ref.read(playbackProvider.notifier);
    state = state.copyWith(
      project: saved,
      isEditorOpen: true,
      isDirty: false,
      canUndo: false,
      canRedo: false,
      resetAutosave: true,
      recentProjects: cache.getRecentProjects(),
      clearError: true,
    );
    syncPreviewSize();
    playback.seekUs(0);
    return true;
  }

  void newProject({
    String? name,
    int? width,
    int? height,
    FrameRate? fps,
    bool asDraft = false,
  }) {
    _projectOpenRequest++;
    _lastClosedProjectPath = null;
    _invalidateProjectSession();
    _history.clear();
    _resetRevisionTracking();
    _releaseProjectMemory();
    final id = _newId();
    final cache = ref.read(sqliteCacheProvider);
    final defaultPath = cache.defaultProjectFilePath(id);
    final nowIso = DateTime.now().toIso8601String();
    final fresh = VideoProject.createDefault(
      id: id,
      name: (name != null && name.trim().isNotEmpty)
          ? name.trim()
          : 'Untitled Project',
    ).copyWith(
      width: width ?? 1920,
      height: height ?? 1080,
      fps: fps ?? FrameRate.fps30,
      filePath: asDraft ? null : defaultPath,
      updatedAtIso: asDraft ? null : nowIso,
    );

    state = state.copyWith(
      project: fresh,
      resetAutosave: true,
      isEditorOpen: true,
      canUndo: false,
      canRedo: false,
      isDirty: _hasUnsavedChanges,
      clearError: true,
    );
    syncPreviewSize();

    if (!asDraft) {
      unawaited(saveProject(expectedSession: _projectSessionToken));
    }
  }

  Future<void> createAndOpenProject({
    required String name,
    int width = 1920,
    int height = 1080,
    FrameRate fps = FrameRate.fps30,
    String? folderId,
  }) async {
    final request = ++_projectOpenRequest;
    if (!await _checkpointBeforeSwitch() || !ref.mounted ||
        request != _projectOpenRequest) {
      return;
    }
    _invalidateProjectSession();
    final sessionToken = _projectSessionToken;
    final id = _newId();
    final cache = ref.read(sqliteCacheProvider);
    final defaultPath = cache.defaultProjectFilePath(id);
    final nowIso = DateTime.now().toIso8601String();
    final fresh = VideoProject.createDefault(
      id: id,
      name: name.trim().isEmpty ? 'Untitled Project' : name.trim(),
    ).copyWith(
      width: width,
      height: height,
      fps: fps,
      filePath: defaultPath,
      updatedAtIso: nowIso,
    );

    final saved = await _queueWrite(() async {
      if (!ref.mounted || _projectSessionToken != sessionToken) return null;
      return ref.read(projectRepositoryProvider).saveProject(fresh, defaultPath);
    });
    if (!ref.mounted || _projectSessionToken != sessionToken ||
        request != _projectOpenRequest || saved == null) {
      return;
    }
    _lastClosedProjectPath = null;
    _invalidateProjectSession();
    _history.clear();
    _resetRevisionTracking();
    _releaseProjectMemory();
    if (folderId != null && folderId.isNotEmpty) {
      cache.moveProjectToFolder(saved.id, folderId);
    }
    state = state.copyWith(
      project: saved,
      resetAutosave: true,
      isEditorOpen: true,
      canUndo: false,
      canRedo: false,
      isDirty: _hasUnsavedChanges,
      recentProjects: cache.getRecentProjects(),
      projectFolders: cache.getProjectFolders(),
      clearError: true,
    );
    syncPreviewSize();
  }

  Future<void> openProject(String filePath) async {
    final request = ++_projectOpenRequest;
    if (!await _checkpointBeforeSwitch() || !ref.mounted ||
        request != _projectOpenRequest) {
      return;
    }
    _invalidateProjectSession();
    final sessionToken = _projectSessionToken;
    try {
      await _saveQueue;
      if (!ref.mounted || _projectSessionToken != sessionToken) return;
      final repo = ref.read(projectRepositoryProvider);
      final loaded = await repo.loadProject(filePath);
      if (!ref.mounted || _projectSessionToken != sessionToken ||
          request != _projectOpenRequest) {
        return;
      }
      _lastClosedProjectPath = null;
      _invalidateProjectSession();
      final openedSession = _projectSessionToken;
      _history.clear();
      _resetRevisionTracking();
      _releaseProjectMemory();
      state = state.copyWith(
        project: loaded,
        resetAutosave: true,
        isEditorOpen: true,
        canUndo: false,
        canRedo: false,
        isDirty: _hasUnsavedChanges,
        recentProjects: ref.read(sqliteCacheProvider).getRecentProjects(),
        clearError: true,
      );
      syncPreviewSize();

      // Regenerate derived visuals (thumbnails/waveforms) in the background
      // for assets saved before background generation completed. Because these
      // are derived cache fields, they do not mark the project dirty.
      for (final asset in loaded.assets) {
        if (asset.isMissing) continue;
        final needsThumb = asset.hasVideo &&
            (asset.thumbnailPath == null ||
                asset.thumbnailPath!.isEmpty ||
                !File(asset.thumbnailPath!).existsSync());
        final needsWave = asset.hasAudio && asset.waveformPeaks.isEmpty;
        if (needsThumb || needsWave) {
          _startAssetVisualsTask(
            asset,
            sessionToken: openedSession,
            projectId: loaded.id,
          );
        }
      }
    } catch (e) {
      if (!ref.mounted || _projectSessionToken != sessionToken) return;
      state = state.copyWith(errorBanner: e.toString());
      _scheduleAutosave();
    }
  }

  Future<T> _queueWrite<T>(Future<T> Function() write) {
    final previous = _saveQueue;
    final finished = Completer<void>();
    _saveQueue = finished.future;
    return () async {
      try {
        if (previous != null) await previous;
        return await write();
      } finally {
        if (identical(_saveQueue, finished.future)) _saveQueue = null;
        finished.complete();
      }
    }();
  }

  Future<bool> saveProject({String? saveAsPath, int? expectedSession}) {
    final token = expectedSession ?? _projectSessionToken;
    final id = state.project.id;
    return _queueWrite(() async {
      if (!_isSessionValid(token, id)) return false;
      final target = saveAsPath ?? state.project.filePath ??
          ref.read(sqliteCacheProvider).defaultProjectFilePath(id);
      return _performSave(token, id, targetPath: target);
    });
  }

  Future<bool> _performSave(
    int token,
    String id, {
    required String targetPath,
    bool automatic = false,
  }) async {
    if (targetPath.isEmpty || !_isSessionValid(token, id)) return false;
    final cache = ref.read(sqliteCacheProvider);
    final repo = ref.read(projectRepositoryProvider);
    final projectSnapshot = state.project;
    final capturedRevision = _revision;
    try {
      final saved = await repo.saveProject(projectSnapshot, targetPath);
      await repo.clearRecoveryFor(id);
      if (!_isSessionValid(token, id)) return false;

      if (capturedRevision > _savedRevision) {
        _savedRevision = capturedRevision;
      }
      // Keep any edits made while the write was in progress. Only the
      // persistence metadata (path + save timestamp) comes from `saved`.
      final merged = state.project.copyWith(
        filePath: saved.filePath,
        updatedAtIso: saved.updatedAtIso,
      );
      List<RecentProjectEntry>? nextRecent;
      try {
        nextRecent = cache.getRecentProjects();
      } catch (e, st) {
        debugPrint('Failed to refresh recent projects after save: $e\n$st');
      }
      state = state.copyWith(
        project: merged,
        isDirty: _hasUnsavedChanges,
        recentProjects: nextRecent,
        autosaveStatus: automatic ? AutosaveStatus.saved : AutosaveStatus.idle,
        lastAutosaveAt: automatic ? DateTime.now() : null,
        clearError: !automatic,
      );
      if (!_hasUnsavedChanges) _cancelAutosaveTimers();
      return true;
    } catch (e) {
      if (_isSessionValid(token, id)) {
        state = automatic
            ? state.copyWith(autosaveStatus: AutosaveStatus.failed)
            : state.copyWith(errorBanner: e.toString());
        debugPrint('Project save failed: $e');
      }
      return false;
    }
  }

  Future<void> renameSavedProject(
      RecentProjectEntry entry, String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final repo = ref.read(projectRepositoryProvider);
    await _queueWrite(() => repo.renameProjectEntry(entry: entry, newName: clean));
    if (!ref.mounted) return;
    final isCurrent = state.project.filePath == entry.filePath ||
        state.project.id == entry.id;
    state = state.copyWith(
      project: isCurrent ? state.project.copyWith(name: clean) : state.project,
      recentProjects: ref.read(sqliteCacheProvider).getRecentProjects(),
    );
  }

  Future<void> deleteSavedProject(
    RecentProjectEntry entry, {
    bool deleteProjectFile = true,
  }) async {
    final repo = ref.read(projectRepositoryProvider);
    await _queueWrite(() =>
        repo.deleteProjectEntry(entry, deleteProjectFile: deleteProjectFile));
    if (!ref.mounted) return;
    state = state.copyWith(
      recentProjects: ref.read(sqliteCacheProvider).getRecentProjects(),
    );
  }

  Future<void> duplicateSavedProject(RecentProjectEntry entry) async {
    final repo = ref.read(projectRepositoryProvider);
    await _queueWrite(() => repo.duplicateProjectEntry(
          entry: entry,
          newId: _newId(),
          newName: '${entry.name} (Copy)',
        ));
    if (!ref.mounted) return;
    state = state.copyWith(
      recentProjects: ref.read(sqliteCacheProvider).getRecentProjects(),
    );
  }

  Future<void> relinkSavedProject(
    RecentProjectEntry entry,
    String newFilePath,
  ) async {
    if (!await File(newFilePath).exists()) return;
    final cache = ref.read(sqliteCacheProvider);
    cache.removeRecentProjectByPath(entry.filePath);
    await openProject(newFilePath);
  }

  void clearErrorBanner() {
    state = state.copyWith(clearError: true);
  }

  void setErrorBanner(String message) {
    state = state.copyWith(errorBanner: message);
  }

  void applyEditorCommand(EditorCommand cmd) {
    _executeCommand(cmd);
  }

  void applyProjectReplacement(VideoProject next, {required String label}) {
    _executeCommand(
      ReplaceProjectSnapshotCommand(
        before: state.project,
        after: next,
        label: label,
      ),
    );
  }

  Future<List<MediaAsset>> importMediaFiles(List<String> paths) async {
    if (paths.isEmpty || !ref.mounted) return const [];
    final sessionToken = _projectSessionToken;
    final projectId = state.project.id;
    state = state.copyWith(isImporting: true, clearError: true);
    final engine = ref.read(engineControllerProvider);
    final cache = ref.read(sqliteCacheProvider);
    final addedAssets = <MediaAsset>[];
    final resolvedAssets = <MediaAsset>[];
    final unsupportedFiles = <String>[];

    for (final filePath in paths) {
      if (!_isSessionValid(sessionToken, projectId)) return const [];
      if (!WindowDropService.isSupportedMediaPath(filePath)) {
        unsupportedFiles.add(p.basename(filePath));
        continue;
      }
      if (!await File(filePath).exists()) {
        unsupportedFiles.add(p.basename(filePath));
        continue;
      }
      if (!_isSessionValid(sessionToken, projectId)) return const [];
      final existing =
          state.project.assets.where((a) => a.filePath == filePath).firstOrNull;
      if (existing != null) {
        resolvedAssets.add(existing);
        continue;
      }

      final probed = await engine.probeMediaAsync(filePath);
      if (!_isSessionValid(sessionToken, projectId)) return const [];
      final id = _newId();
      final name = p.basename(filePath);

      MediaAsset asset;
      if (probed != null && probed.valid) {
        asset = MediaAsset(
          id: id,
          name: name,
          filePath: filePath,
          type: probed.type,
          durationUs: probed.durationUs > 0 ? probed.durationUs : 5000000,
          width: probed.width,
          height: probed.height,
          fpsNum: probed.fpsNum,
          fpsDen: probed.fpsDen,
          hasVideo: probed.hasVideo,
          hasAudio: probed.hasAudio,
          audioSampleRate: probed.audioSampleRate,
          audioChannels: probed.audioChannels,
        );
      } else {
        final ext = p.extension(filePath).toLowerCase();
        final isImg = ['.png', '.jpg', '.jpeg', '.bmp', '.webp'].contains(ext);
        final isAud =
            ['.mp3', '.wav', '.aac', '.flac', '.ogg', '.m4a'].contains(ext);
        asset = MediaAsset(
          id: id,
          name: name,
          filePath: filePath,
          type: isImg
              ? MediaAssetType.image
              : (isAud ? MediaAssetType.audio : MediaAssetType.video),
          durationUs: 5000000,
          hasVideo: !isAud,
          hasAudio: !isImg,
        );
      }
      addedAssets.add(asset);
      resolvedAssets.add(asset);
      cache.cacheMediaMeta(
        filePath: filePath,
        durationUs: asset.durationUs,
        width: asset.width,
        height: asset.height,
      );
    }

    if (!_isSessionValid(sessionToken, projectId)) return const [];

    String? errorMsg;
    if (unsupportedFiles.isNotEmpty) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      errorMsg = isRu
          ? 'Неподдерживаемый формат или недоступный файл: ${unsupportedFiles.join(", ")}'
          : 'Unsupported format or inaccessible file: ${unsupportedFiles.join(", ")}';
    }

    if (addedAssets.isNotEmpty) {
      _bumpRevision();
      state = state.copyWith(
        project: state.project.copyWith(
          assets: [...state.project.assets, ...addedAssets],
        ),
        isDirty: _hasUnsavedChanges,
        isImporting: false,
        errorBanner: errorMsg,
      );
      _scheduleAutosave();

      for (final asset in addedAssets) {
        _startAssetVisualsTask(
          asset,
          sessionToken: sessionToken,
          projectId: projectId,
        );
      }
    } else {
      state = state.copyWith(
        isImporting: false,
        errorBanner: errorMsg,
      );
    }
    return resolvedAssets;
  }

  Future<void> handleExternalDroppedFiles(
    List<String> paths, {
    bool addToTimeline = false,
    String? targetTrackId,
    int? startUs,
  }) async {
    if (paths.isEmpty) return;
    final projectFiles =
        paths.where(WindowDropService.isSupportedProjectPath).toList();
    if (projectFiles.isNotEmpty) {
      await openProject(projectFiles.first);
      return;
    }

    if (!state.isEditorOpen) {
      state = state.copyWith(isEditorOpen: true);
    }
    final assets = await importMediaFiles(paths);
    if (addToTimeline && assets.isNotEmpty) {
      var cursorUs = startUs;
      for (final asset in assets) {
        addAssetToTimeline(
          asset,
          trackId: targetTrackId,
          startUs: cursorUs,
        );
        if (cursorUs != null) {
          cursorUs += asset.durationUs;
        }
      }
    }
  }

  void _startAssetVisualsTask(
    MediaAsset asset, {
    required int sessionToken,
    required String projectId,
  }) {
    if (!_isSessionValid(sessionToken, projectId)) return;
    late final Future<void> task;
    task = _populateAssetVisuals(
      asset,
      sessionToken: sessionToken,
      projectId: projectId,
    ).whenComplete(() {
      _activeVisualTasks.remove(task);
    });
    _activeVisualTasks.add(task);
    unawaited(task);
  }

  Future<void> _populateAssetVisuals(
    MediaAsset asset, {
    required int sessionToken,
    required String projectId,
  }) async {
    if (!_isSessionValid(sessionToken, projectId)) return;
    final engine = ref.read(engineControllerProvider);
    final cache = ref.read(sqliteCacheProvider);
    String? thumbPath;
    List<double>? peaks;

    if (asset.hasVideo) {
      final outPng = cache.thumbnailPathFor(asset.id);
      final ts =
          asset.type == MediaAssetType.image ? 0 : (asset.durationUs ~/ 4);
      try {
        final ok = await engine.extractThumbnailAsync(
          asset.filePath,
          ts,
          240,
          136,
          outPng,
        );
        if (ok) {
          thumbPath = outPng;
        } else {
          final partial = File(outPng);
          if (partial.existsSync() && partial.lengthSync() == 0) {
            try {
              partial.deleteSync();
            } catch (e) {
              debugPrint('Failed to clean empty thumbnail $outPng: $e');
            }
          }
        }
      } catch (e, st) {
        debugPrint('Thumbnail extraction failed for ${asset.id}: $e\n$st');
      }
      if (!_isSessionValid(sessionToken, projectId)) return;
    }

    if (asset.hasAudio) {
      try {
        final extracted = await engine.extractWaveformAsync(asset.filePath, 160);
        if (extracted.isNotEmpty) peaks = extracted;
      } catch (e, st) {
        debugPrint('Waveform extraction failed for ${asset.id}: $e\n$st');
      }
      if (!_isSessionValid(sessionToken, projectId)) return;
    }

    if (thumbPath == null && peaks == null) return;
    if (!_isSessionValid(sessionToken, projectId)) return;

    if (thumbPath != null) {
      try {
        cache.cacheMediaMeta(
          filePath: asset.filePath,
          durationUs: asset.durationUs,
          width: asset.width,
          height: asset.height,
          thumbnailPath: thumbPath,
        );
      } catch (e, st) {
        debugPrint('Failed to update media_cache thumbnail for ${asset.id}: $e\n$st');
      }
    }

    // Apply derived visual cache fields ONLY if the asset is still present in
    // the active project. Because thumbnails and waveforms are derived caches
    // (not user edits), they must NEVER increment _revision or mark a saved
    // project dirty.
    final currentAssets = state.project.assets;
    if (!currentAssets.any((a) => a.id == asset.id)) return;
    final nextAssets = currentAssets
        .map((a) => a.id == asset.id
            ? a.copyWith(
                thumbnailPath: thumbPath ?? a.thumbnailPath,
                waveformPeaks: peaks ?? a.waveformPeaks,
              )
            : a)
        .toList();
    state = state.copyWith(
      project: state.project.copyWith(assets: nextAssets),
      isDirty: _hasUnsavedChanges,
    );
  }

  void addAssetToTimeline(
    MediaAsset asset, {
    String? trackId,
    int? startUs,
  }) {
    final targetTrack =
        _resolveTrackForMedia(asset.type, preferredTrackId: trackId);
    if (targetTrack == null || targetTrack.locked) return;

    final insertUs = startUs ?? _nextAvailableEndOnTrack(targetTrack.id);
    final snappedUs = _applySnap(insertUs);
    final clipKind = switch (asset.type) {
      MediaAssetType.image => ClipKind.image,
      MediaAssetType.audio => ClipKind.audio,
      MediaAssetType.video => ClipKind.video,
    };

    final clip = TimelineClip(
      id: _newId(),
      trackId: targetTrack.id,
      kind: clipKind,
      name: asset.name,
      assetId: asset.id,
      timelineStartUs: snappedUs,
      durationUs: asset.durationUs,
      sourceInUs: 0,
      maxSourceDurationUs:
          asset.type == MediaAssetType.image ? 3600000000 : asset.durationUs,
    );
    _executeCommand(AddClipCommand(clip));
    ref.read(playbackProvider.notifier).selectClip(clip.id);
  }

  void addTextClip({
    String? trackId,
    int? startUs,
    String content = 'Vexumi Title',
  }) {
    TimelineTrack? targetTrack;
    if (trackId != null) {
      targetTrack =
          state.project.tracks.where((t) => t.id == trackId).firstOrNull;
    }
    targetTrack ??= state.project.tracks
        .where((t) => t.kind == TrackKind.text && !t.locked)
        .firstOrNull;
    targetTrack ??= state.project.tracks
        .where((t) => t.kind == TrackKind.video && !t.locked)
        .lastOrNull;
    if (targetTrack == null || targetTrack.locked) return;

    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final atUs = _applySnap(startUs ?? playhead);
    final clip = TimelineClip(
      id: _newId(),
      trackId: targetTrack.id,
      kind: ClipKind.text,
      name: content,
      timelineStartUs: atUs,
      durationUs: 4000000,
      textData: ClipTextData(content: content),
    );
    if (!state.isEditorOpen) {
      state = state.copyWith(isEditorOpen: true);
    }
    _executeCommand(AddClipCommand(clip));
    ref.read(playbackProvider.notifier).selectClip(clip.id);
  }

  void moveClip(
    String clipId,
    String targetTrackId,
    int newStartUs, {
    bool independent = false,
  }) {
    final clip = state.project.clipById(clipId);
    final sourceTrack =
        state.project.tracks.where((t) => t.id == clip?.trackId).firstOrNull;
    final track =
        state.project.tracks.where((t) => t.id == targetTrackId).firstOrNull;
    if (clip == null ||
        track == null ||
        track.locked ||
        (sourceTrack?.locked ?? false)) {
      return;
    }
    if (!_isClipCompatibleWithTrack(clip.kind, track.kind)) return;

    if (!independent) {
      final group = RippleEditRules.resolveClipGroup(
        state.project,
        clip,
        includeLinkedAv: true,
      );
      if (group.length > 1) {
        final lockedTrackIds = state.project.tracks
            .where((t) => t.locked)
            .map((t) => t.id)
            .toSet();
        if (group.any((m) => lockedTrackIds.contains(m.trackId))) {
          final isRu = ref.read(settingsProvider).language.name == 'ru';
          setErrorBanner(
            isRu
                ? 'Невозможно переместить группу: одна из дорожек заблокирована.'
                : 'Cannot move group: a member track is locked.',
          );
          return;
        }
        final minStartUs = group.map((m) => m.timelineStartUs).reduce(min);
        final rawDeltaUs =
            (newStartUs < 0 ? 0 : newStartUs) - clip.timelineStartUs;
        final effectiveDeltaUs = max(-minStartUs, rawDeltaUs);
        final srcIdx =
            state.project.tracks.indexWhere((t) => t.id == clip.trackId);
        final dstIdx =
            state.project.tracks.indexWhere((t) => t.id == targetTrackId);
        final trackDelta =
            (srcIdx >= 0 && dstIdx >= 0) ? (dstIdx - srcIdx) : 0;

        final targets = <String, ({String trackId, int startUs})>{};
        for (final m in group) {
          var nextTrackId = m.trackId;
          if (m.id == clip.id) {
            nextTrackId = targetTrackId;
          } else if (trackDelta != 0) {
            final mIdx =
                state.project.tracks.indexWhere((t) => t.id == m.trackId);
            final candIdx = mIdx + trackDelta;
            if (mIdx >= 0 &&
                candIdx >= 0 &&
                candIdx < state.project.tracks.length) {
              final candTrack = state.project.tracks[candIdx];
              if (!candTrack.locked &&
                  _isClipCompatibleWithTrack(m.kind, candTrack.kind)) {
                nextTrackId = candTrack.id;
              }
            }
          }
          targets[m.id] = (
            trackId: nextTrackId,
            startUs: max(0, m.timelineStartUs + effectiveDeltaUs),
          );
        }
        moveSelectedClips(targets, expandGroups: false);
        return;
      }
    }

    final clampedStart = newStartUs < 0 ? 0 : newStartUs;
    if (clip.trackId == targetTrackId && clip.timelineStartUs == clampedStart) {
      return;
    }
    _executeCommand(MoveClipCommand(
      clipId: clipId,
      oldTrackId: clip.trackId,
      oldStartUs: clip.timelineStartUs,
      newTrackId: targetTrackId,
      newStartUs: clampedStart,
    ));
  }

  void trimClip(
    String clipId, {
    required int newStartUs,
    required int newDurationUs,
    required int newSourceInUs,
    bool independentAv = false,
    bool isHeadTrim = false,
  }) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return;
    final track =
        state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
    if (track?.locked ?? false) return;

    if (independentAv) {
      independentTrimClip(
        clipId,
        newStartUs: newStartUs,
        newDurationUs: newDurationUs,
        isHeadTrim: isHeadTrim,
      );
      return;
    }

    final linkedGroup = RippleEditRules.resolveLinkedGroup(state.project, clip);
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    if (linkedGroup.any((m) => lockedTrackIds.contains(m.trackId))) {
      return;
    }

    final clampedStart = newStartUs < 0 ? 0 : newStartUs;
    final clampedSrcIn = newSourceInUs < 0 ? 0 : newSourceInUs;
    var clampedDur = newDurationUs < 80000 ? 80000 : newDurationUs;
    if (clip.kind == ClipKind.video || clip.kind == ClipKind.audio) {
      final maxTimelineFromSource =
          ((clip.maxSourceDurationUs - clampedSrcIn) / clip.speed).floor();
      if (maxTimelineFromSource > 80000 && clampedDur > maxTimelineFromSource) {
        clampedDur = maxTimelineFromSource;
      }
    }

    if (clampedStart == clip.timelineStartUs &&
        clampedDur == clip.durationUs &&
        clampedSrcIn == clip.sourceInUs) {
      return;
    }

    if (linkedGroup.length <= 1) {
      _executeCommand(TrimClipCommand(
        clipId: clipId,
        oldStartUs: clip.timelineStartUs,
        oldDurationUs: clip.durationUs,
        oldSourceInUs: clip.sourceInUs,
        newStartUs: clampedStart,
        newDurationUs: clampedDur,
        newSourceInUs: clampedSrcIn,
      ));
      return;
    }

    // Synchronous trim across a linked A/V group: apply the same head/tail
    // delta to all linked partners while preserving any existing J/L cut offset.
    final deltaStartUs = clampedStart - clip.timelineStartUs;
    final deltaDurUs = clampedDur - clip.durationUs;
    final commands = <EditorCommand>[];
    for (final m in linkedGroup) {
      if (m.id == clip.id) {
        commands.add(TrimClipCommand(
          clipId: m.id,
          oldStartUs: m.timelineStartUs,
          oldDurationUs: m.durationUs,
          oldSourceInUs: m.sourceInUs,
          newStartUs: clampedStart,
          newDurationUs: clampedDur,
          newSourceInUs: clampedSrcIn,
        ));
        continue;
      }
      final mStart = max(0, m.timelineStartUs + deltaStartUs);
      final mActualStartDelta = mStart - m.timelineStartUs;
      var mDur = max(80000, m.durationUs + deltaDurUs);
      var mSrcIn = m.sourceInUs;
      if (m.kind == ClipKind.video || m.kind == ClipKind.audio) {
        mSrcIn = max(0, m.sourceInUs + (mActualStartDelta * m.speed).round());
        final maxTimelineFromSource =
            ((m.maxSourceDurationUs - mSrcIn) / m.speed).floor();
        if (maxTimelineFromSource > 80000 && mDur > maxTimelineFromSource) {
          mDur = maxTimelineFromSource;
        }
      }
      commands.add(TrimClipCommand(
        clipId: m.id,
        oldStartUs: m.timelineStartUs,
        oldDurationUs: m.durationUs,
        oldSourceInUs: m.sourceInUs,
        newStartUs: mStart,
        newDurationUs: mDur,
        newSourceInUs: mSrcIn,
      ));
    }
    _executeCommand(BatchEditorCommand(
      commands: commands,
      label: 'Trim linked clips',
    ));
  }

  /// Independently trims one side (audio or video) of a clip or linked A/V
  /// pair to create or adjust a J-cut or L-cut without breaking content sync.
  bool independentTrimClip(
    String clipId, {
    required int newStartUs,
    required int newDurationUs,
    bool isHeadTrim = false,
    bool rollAdjacentOnSameTrack = true,
  }) {
    final beforeClips = state.project.clips;
    final res = RippleEditRules.computeIndependentAvTrimClips(
      state.project,
      clipId: clipId,
      newStartUs: newStartUs,
      newDurationUs: newDurationUs,
      isHeadTrim: isHeadTrim,
      rollAdjacentOnSameTrack: rollAdjacentOnSameTrack,
      assignGroupIdIfImplicit: _newId(),
    );
    if (!res.canEdit) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      final msg = isRu ? res.blockedReasonRu : res.blockedReasonEn;
      if (msg != null) setErrorBanner(msg);
      return false;
    }
    if (listEquals(beforeClips, res.clips)) return true;
    _executeCommand(JLCutCommand(
      beforeClips: beforeClips,
      afterClips: res.clips,
      label: isHeadTrim ? 'J-cut trim' : 'L-cut trim',
    ));
    return true;
  }

  /// Computes a live preview map for an in-progress independent A/V (J/L cut)
  /// trim drag without mutating undo history.
  ({
    Map<String, ({int startUs, int durationUs, int sourceInUs})> previewByClip,
    bool canEdit,
    String? blockedReason,
  }) previewIndependentTrimClip(
    String clipId, {
    required int newStartUs,
    required int newDurationUs,
    bool isHeadTrim = false,
    bool rollAdjacentOnSameTrack = true,
  }) {
    final res = RippleEditRules.computeIndependentAvTrimClips(
      state.project,
      clipId: clipId,
      newStartUs: newStartUs,
      newDurationUs: newDurationUs,
      isHeadTrim: isHeadTrim,
      rollAdjacentOnSameTrack: rollAdjacentOnSameTrack,
    );
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    return (
      previewByClip: <String, ({int startUs, int durationUs, int sourceInUs})>{
        for (final c in res.clips)
          c.id: (
            startUs: c.timelineStartUs,
            durationUs: c.durationUs,
            sourceInUs: c.sourceInUs,
          ),
      },
      canEdit: res.canEdit,
      blockedReason: isRu ? res.blockedReasonRu : res.blockedReasonEn,
    );
  }

  /// Applies a J-cut on [clipId] (or its linked audio partner) so the audio
  /// begins [leadInUs] earlier than its current start while keeping source
  /// media content synchronized.
  bool applyJCut(
    String clipId, {
    required int leadInUs,
    bool rollAdjacentOnSameTrack = true,
  }) {
    final seed = state.project.clipById(clipId);
    if (seed == null) return false;
    final group = RippleEditRules.resolveLinkedGroup(state.project, seed);
    final audioTarget =
        group.where((c) => c.kind == ClipKind.audio).firstOrNull ?? seed;
    final nextStartUs = audioTarget.timelineStartUs - leadInUs;
    final nextDurUs = audioTarget.timelineEndUs - nextStartUs;
    return independentTrimClip(
      audioTarget.id,
      newStartUs: nextStartUs,
      newDurationUs: nextDurUs,
      isHeadTrim: true,
      rollAdjacentOnSameTrack: rollAdjacentOnSameTrack,
    );
  }

  /// Applies an L-cut on [clipId] (or its linked audio partner) so the audio
  /// continues [tailOutUs] past its current end while keeping source media
  /// content synchronized.
  bool applyLCut(
    String clipId, {
    required int tailOutUs,
    bool rollAdjacentOnSameTrack = true,
  }) {
    final seed = state.project.clipById(clipId);
    if (seed == null) return false;
    final group = RippleEditRules.resolveLinkedGroup(state.project, seed);
    final audioTarget =
        group.where((c) => c.kind == ClipKind.audio).firstOrNull ?? seed;
    return independentTrimClip(
      audioTarget.id,
      newStartUs: audioTarget.timelineStartUs,
      newDurationUs: audioTarget.durationUs + tailOutUs,
      isHeadTrim: false,
      rollAdjacentOnSameTrack: rollAdjacentOnSameTrack,
    );
  }

  /// Aligns the boundaries of a linked A/V group back to the reference video
  /// clip (or [clipId]), resetting any J-cut or L-cut offset on explicit user
  /// request while keeping source content synchronized.
  bool alignLinkedAvBoundaries(String clipId) {
    final seed = state.project.clipById(clipId);
    if (seed == null) return false;
    final group = RippleEditRules.resolveLinkedGroup(state.project, seed);
    if (group.length < 2) return false;
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    if (group.any((m) => lockedTrackIds.contains(m.trackId))) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      setErrorBanner(
        isRu
            ? 'Невозможно выровнять границы: связанная дорожка заблокирована.'
            : 'Cannot align boundaries: a linked track is locked.',
      );
      return false;
    }
    final refClip =
        group.where((c) => c.kind == ClipKind.video).firstOrNull ?? seed;
    final updatedById = <String, TimelineClip>{};
    for (final m in group) {
      if (m.id == refClip.id) continue;
      final deltaStartUs = refClip.timelineStartUs - m.timelineStartUs;
      final nextSrcIn = (m.kind == ClipKind.video || m.kind == ClipKind.audio)
          ? max(0, m.sourceInUs + (deltaStartUs * m.speed).round())
          : m.sourceInUs;
      updatedById[m.id] = m.copyWith(
        timelineStartUs: refClip.timelineStartUs,
        durationUs: refClip.durationUs,
        sourceInUs: nextSrcIn,
      );
    }
    if (updatedById.isEmpty) return true;
    final beforeClips = state.project.clips;
    final afterClips = beforeClips
        .map((c) => updatedById[c.id] ?? c)
        .toList(growable: false);
    if (listEquals(beforeClips, afterClips)) return true;
    _executeCommand(JLCutCommand(
      beforeClips: beforeClips,
      afterClips: afterClips,
      label: 'Align A/V boundaries',
    ));
    return true;
  }

  /// Performs a frame-accurate Ripple Trim on [clipId] (head or tail),
  /// shifting all subsequent clips on unlocked tracks by the duration delta
  /// while keeping linked audio/video synchronized and undoable in one step.
  void rippleTrimClip(
    String clipId, {
    required int newStartUs,
    required int newDurationUs,
    required int newSourceInUs,
    bool isHeadTrim = false,
  }) {
    final beforeClips = state.project.clips;
    final afterClips = RippleEditRules.computeRippleTrimClips(
      state.project,
      clipId: clipId,
      newStartUs: newStartUs,
      newDurationUs: newDurationUs,
      newSourceInUs: newSourceInUs,
      isHeadTrim: isHeadTrim,
    );
    if (listEquals(beforeClips, afterClips)) return;
    _executeCommand(RippleTrimCommand(
      beforeClips: beforeClips,
      afterClips: afterClips,
    ));
  }

  /// Computes a live preview map (`clipId -> (startUs, durationUs, sourceInUs)`)
  /// for an in-progress Ripple Trim drag without mutating undo history.
  Map<String, ({int startUs, int durationUs, int sourceInUs})>
      previewRippleTrim(
    String clipId, {
    required int newStartUs,
    required int newDurationUs,
    required int newSourceInUs,
    bool isHeadTrim = false,
  }) {
    final afterClips = RippleEditRules.computeRippleTrimClips(
      state.project,
      clipId: clipId,
      newStartUs: newStartUs,
      newDurationUs: newDurationUs,
      newSourceInUs: newSourceInUs,
      isHeadTrim: isHeadTrim,
    );
    return <String, ({int startUs, int durationUs, int sourceInUs})>{
      for (final c in afterClips)
        c.id: (
          startUs: c.timelineStartUs,
          durationUs: c.durationUs,
          sourceInUs: c.sourceInUs,
        ),
    };
  }

  /// Performs a frame-accurate Slip Edit on [clipId] (shifting `sourceInUs`
  /// while keeping `timelineStartUs` and `durationUs` constant) as one undoable
  /// command. Returns `false` and populates `errorBanner` if blocked.
  bool slipClip(
    String clipId, {
    int? timelineDeltaUs,
    int? newSourceInUs,
  }) {
    final beforeClips = state.project.clips;
    final res = RippleEditRules.computeSlipEditClips(
      state.project,
      clipId: clipId,
      timelineDeltaUs: timelineDeltaUs,
      newSourceInUs: newSourceInUs,
    );
    if (!res.canEdit) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      final msg = isRu ? res.blockedReasonRu : res.blockedReasonEn;
      if (msg != null) setErrorBanner(msg);
      return false;
    }
    if (listEquals(beforeClips, res.clips)) return true;
    _executeCommand(SlipEditCommand(
      beforeClips: beforeClips,
      afterClips: res.clips,
    ));
    return true;
  }

  /// Computes a live preview map (`clipId -> (startUs, durationUs, sourceInUs)`)
  /// for an in-progress Slip Edit drag without mutating undo history.
  ({
    Map<String, ({int startUs, int durationUs, int sourceInUs})> previewByClip,
    bool canEdit,
    String? blockedReason,
  }) previewSlipClip(
    String clipId, {
    int? timelineDeltaUs,
    int? newSourceInUs,
  }) {
    final res = RippleEditRules.computeSlipEditClips(
      state.project,
      clipId: clipId,
      timelineDeltaUs: timelineDeltaUs,
      newSourceInUs: newSourceInUs,
    );
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    return (
      previewByClip: <String, ({int startUs, int durationUs, int sourceInUs})>{
        for (final c in res.clips)
          c.id: (
            startUs: c.timelineStartUs,
            durationUs: c.durationUs,
            sourceInUs: c.sourceInUs,
          ),
      },
      canEdit: res.canEdit,
      blockedReason: isRu ? res.blockedReasonRu : res.blockedReasonEn,
    );
  }

  /// Performs a frame-accurate Slide Edit on [clipId] between its adjacent
  /// left and right neighbors as one undoable command. Returns `false` and
  /// populates `errorBanner` if eligible neighbors are missing or locked.
  bool slideClip(
    String clipId, {
    int? timelineDeltaUs,
    int? newStartUs,
  }) {
    final beforeClips = state.project.clips;
    final res = RippleEditRules.computeSlideEditClips(
      state.project,
      clipId: clipId,
      timelineDeltaUs: timelineDeltaUs,
      newStartUs: newStartUs,
    );
    if (!res.canEdit) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      final msg = isRu ? res.blockedReasonRu : res.blockedReasonEn;
      if (msg != null) setErrorBanner(msg);
      return false;
    }
    if (listEquals(beforeClips, res.clips)) return true;
    _executeCommand(SlideEditCommand(
      beforeClips: beforeClips,
      afterClips: res.clips,
    ));
    return true;
  }

  /// Computes a live preview map (`clipId -> (startUs, durationUs, sourceInUs)`)
  /// for an in-progress Slide Edit drag without mutating undo history.
  ({
    Map<String, ({int startUs, int durationUs, int sourceInUs})> previewByClip,
    bool canEdit,
    String? blockedReason,
    Set<String> involvedClipIds,
  }) previewSlideClip(
    String clipId, {
    int? timelineDeltaUs,
    int? newStartUs,
  }) {
    final res = RippleEditRules.computeSlideEditClips(
      state.project,
      clipId: clipId,
      timelineDeltaUs: timelineDeltaUs,
      newStartUs: newStartUs,
    );
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    return (
      previewByClip: <String, ({int startUs, int durationUs, int sourceInUs})>{
        for (final c in res.clips)
          c.id: (
            startUs: c.timelineStartUs,
            durationUs: c.durationUs,
            sourceInUs: c.sourceInUs,
          ),
      },
      canEdit: res.canEdit,
      blockedReason: isRu ? res.blockedReasonRu : res.blockedReasonEn,
      involvedClipIds: res.involvedClipIds,
    );
  }

  /// Performs a frame-accurate Roll Edit on the shared boundary between two
  /// adjacent clips as one undoable command. Returns `false` and populates
  /// `errorBanner` if the boundary has no adjacent neighbor or is locked.
  bool rollEditClips({
    String? leftClipId,
    String? rightClipId,
    int? newBoundaryUs,
    int? timelineDeltaUs,
  }) {
    final beforeClips = state.project.clips;
    final res = RippleEditRules.computeRollEditClips(
      state.project,
      leftClipId: leftClipId,
      rightClipId: rightClipId,
      newBoundaryUs: newBoundaryUs,
      timelineDeltaUs: timelineDeltaUs,
    );
    if (!res.canEdit) {
      final isRu = ref.read(settingsProvider).language.name == 'ru';
      final msg = isRu ? res.blockedReasonRu : res.blockedReasonEn;
      if (msg != null) setErrorBanner(msg);
      return false;
    }
    if (listEquals(beforeClips, res.clips)) return true;
    _executeCommand(RollEditCommand(
      beforeClips: beforeClips,
      afterClips: res.clips,
    ));
    return true;
  }

  /// Computes a live preview map (`clipId -> (startUs, durationUs, sourceInUs)`)
  /// for an in-progress Roll Edit drag without mutating undo history.
  ({
    Map<String, ({int startUs, int durationUs, int sourceInUs})> previewByClip,
    bool canEdit,
    String? blockedReason,
    Set<String> involvedClipIds,
    int? boundaryUs,
  }) previewRollEditClips({
    String? leftClipId,
    String? rightClipId,
    int? newBoundaryUs,
    int? timelineDeltaUs,
  }) {
    final res = RippleEditRules.computeRollEditClips(
      state.project,
      leftClipId: leftClipId,
      rightClipId: rightClipId,
      newBoundaryUs: newBoundaryUs,
      timelineDeltaUs: timelineDeltaUs,
    );
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    return (
      previewByClip: <String, ({int startUs, int durationUs, int sourceInUs})>{
        for (final c in res.clips)
          c.id: (
            startUs: c.timelineStartUs,
            durationUs: c.durationUs,
            sourceInUs: c.sourceInUs,
          ),
      },
      canEdit: res.canEdit,
      blockedReason: isRu ? res.blockedReasonRu : res.blockedReasonEn,
      involvedClipIds: res.involvedClipIds,
      boundaryUs: res.boundaryUs,
    );
  }

  void splitClipAtPlayhead({String? clipId}) {
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final targetId = clipId ?? ref.read(playbackProvider).selectedClipId;

    TimelineClip? target;
    if (targetId != null) {
      final candidate = state.project.clipById(targetId);
      if (candidate != null &&
          playhead > candidate.timelineStartUs + 40000 &&
          playhead < candidate.timelineEndUs - 40000) {
        target = candidate;
      }
    }
    target ??= state.project.clips
        .where((c) =>
            playhead > c.timelineStartUs + 40000 &&
            playhead < c.timelineEndUs - 40000)
        .firstOrNull;
    if (target == null) return;

    final track =
        state.project.tracks.where((t) => t.id == target!.trackId).firstOrNull;
    if (track?.locked ?? false) return;

    final rightId = _newId();
    _executeCommand(SplitClipCommand(
      originalClip: target,
      splitAtTimelineUs: state.project.fps.snapToFrameUs(playhead),
      rightClipId: rightId,
    ));
    ref.read(playbackProvider.notifier).selectClip(rightId);
  }

  void deleteSelectedClip() => deleteSelectedClips();

  void deleteSelectedClips() {
    final selectedIds = ref.read(playbackProvider).selectedClipIds;
    if (selectedIds.isEmpty) return;
    final commands = <EditorCommand>[];
    for (final id in selectedIds) {
      final clip = state.project.clipById(id);
      if (clip == null) continue;
      final track =
          state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
      if (track?.locked ?? false) continue;
      commands.add(DeleteClipCommand(clip));
    }
    if (commands.isEmpty) return;
    _executeCommand(BatchEditorCommand(
      commands: commands,
      label: commands.length == 1 ? 'Delete clip' : 'Delete clips',
    ));
    ref.read(playbackProvider.notifier).selectClip(null);
  }

  void rippleDeleteSelectedClip() => rippleDeleteSelectedClips();

  /// Deletes selected clips and closes the resulting timeline gap(s) across
  /// unlocked tracks in a single undoable operation.
  void rippleDeleteSelectedClips({Set<String>? clipIds}) {
    final targetIds = clipIds ?? ref.read(playbackProvider).selectedClipIds;
    if (targetIds.isEmpty) return;
    final beforeClips = state.project.clips;
    final afterClips =
        RippleEditRules.computeRippleDeleteClips(state.project, targetIds);
    if (listEquals(beforeClips, afterClips)) return;
    _executeCommand(RippleDeleteCommand(
      beforeClips: beforeClips,
      afterClips: afterClips,
      label: targetIds.length == 1 ? 'Ripple delete clip' : 'Ripple delete clips',
    ));
    ref.read(playbackProvider.notifier).selectClip(null);
  }

  /// Links two or more clips on unlocked tracks into a synchronized A/V group.
  /// When [enforceDistinctTracks] or [enforceOverlap] is true (the default for
  /// UI [linkSelectedClips]), rejects multiple clips on the same track or
  /// completely non-overlapping clips so unrelated media cannot be accidentally
  /// merged.
  bool linkClips(
    Set<String> clipIds, {
    bool enforceDistinctTracks = false,
    bool enforceOverlap = false,
  }) {
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final requested =
        state.project.clips.where((c) => clipIds.contains(c.id)).toList();
    if (requested.length < 2) {
      setErrorBanner(
        isRu
            ? 'Выберите минимум два клипа для связывания.'
            : 'Select at least two clips to link.',
      );
      return false;
    }
    if (requested.any((c) => lockedTrackIds.contains(c.trackId))) {
      setErrorBanner(
        isRu
            ? 'Невозможно связать клипы на заблокированной дорожке.'
            : 'Cannot link clips on a locked track.',
      );
      return false;
    }
    if (enforceDistinctTracks) {
      final trackSet = requested.map((c) => c.trackId).toSet();
      if (trackSet.length != requested.length) {
        setErrorBanner(
          isRu
              ? 'Связанные A/V-клипы должны находиться на разных дорожках.'
              : 'Linked A/V clips must reside on different tracks.',
        );
        return false;
      }
    }
    if (enforceOverlap) {
      final maxStart =
          requested.map((c) => c.timelineStartUs).reduce(max);
      final minEnd = requested.map((c) => c.timelineEndUs).reduce(min);
      if (minEnd <= maxStart) {
        setErrorBanner(
          isRu
              ? 'Невозможно связать непересекающиеся по времени клипы.'
              : 'Cannot link clips that do not overlap in time.',
        );
        return false;
      }
    }

    final groupId = _newId();
    final eligibleIds = requested.map((c) => c.id).toSet();
    final nextClips = state.project.clips
        .map((c) => eligibleIds.contains(c.id)
            ? c.copyWith(linkedGroupId: groupId, unlinked: false)
            : c)
        .toList();
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(clips: nextClips),
      label: 'Link clips',
    ));
    return true;
  }

  bool linkSelectedClips({
    bool enforceDistinctTracks = true,
    bool enforceOverlap = true,
  }) =>
      linkClips(
        ref.read(playbackProvider).selectedClipIds,
        enforceDistinctTracks: enforceDistinctTracks,
        enforceOverlap: enforceOverlap,
      );

  /// Unlinks the specified clips (and any explicit or implicit linked partners)
  /// on unlocked tracks in a single undoable operation.
  bool unlinkClips(Set<String> clipIds) {
    if (clipIds.isEmpty) return false;
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();

    final expandedIds = <String>{};
    for (final id in clipIds) {
      final seed = state.project.clipById(id);
      if (seed == null) continue;
      final group = RippleEditRules.resolveLinkedGroup(state.project, seed);
      for (final m in group) {
        expandedIds.add(m.id);
      }
    }
    if (expandedIds.isEmpty) return false;

    final targetClips = state.project.clips
        .where((c) => expandedIds.contains(c.id))
        .toList();
    if (targetClips.any((c) => lockedTrackIds.contains(c.trackId))) {
      setErrorBanner(
        isRu
            ? 'Невозможно разъединить клипы: связанная дорожка заблокирована.'
            : 'Cannot unlink clips: a linked track is locked.',
      );
      return false;
    }

    var changed = false;
    final nextClips = state.project.clips.map((c) {
      if (expandedIds.contains(c.id) &&
          (c.linkedGroupId != null || !c.unlinked)) {
        changed = true;
        return c.copyWith(clearLinkedGroupId: true, unlinked: true);
      }
      return c;
    }).toList();
    if (!changed) return false;
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(clips: nextClips),
      label: 'Unlink clips',
    ));
    return true;
  }

  bool unlinkSelectedClips() =>
      unlinkClips(ref.read(playbackProvider).selectedClipIds);

  /// Expands the current selection (or [clipId]) to include all linked A/V
  /// partner clips on unlocked tracks.
  Set<String> selectLinkedClips({String? clipId}) {
    final seeds = clipId != null
        ? <String>{clipId}
        : ref.read(playbackProvider).selectedClipIds;
    if (seeds.isEmpty) return const <String>{};
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final linkedIds = <String>[];
    for (final id in seeds) {
      final seed = state.project.clipById(id);
      if (seed == null) continue;
      final group = RippleEditRules.resolveLinkedGroup(state.project, seed);
      for (final m in group) {
        if (!lockedTrackIds.contains(m.trackId) && !linkedIds.contains(m.id)) {
          linkedIds.add(m.id);
        }
      }
    }
    if (linkedIds.isNotEmpty) {
      ref.read(playbackProvider.notifier).selectAllClips(linkedIds);
    }
    return linkedIds.toSet();
  }

  /// Groups two or more clips across one or more unlocked tracks into a user
  /// clip group (`groupId`) without altering `linkedGroupId` or `unlinked`.
  bool groupClips(Set<String> clipIds) {
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final requested =
        state.project.clips.where((c) => clipIds.contains(c.id)).toList();
    if (requested.length < 2) {
      setErrorBanner(
        isRu
            ? 'Выберите минимум два клипа для группировки.'
            : 'Select at least two clips to group.',
      );
      return false;
    }
    if (requested.any((c) => lockedTrackIds.contains(c.trackId))) {
      setErrorBanner(
        isRu
            ? 'Невозможно сгруппировать клипы на заблокированной дорожке.'
            : 'Cannot group clips on a locked track.',
      );
      return false;
    }

    final newGroupId = _newId();
    final targetIds = requested.map((c) => c.id).toSet();
    final nextClips = state.project.clips
        .map((c) => targetIds.contains(c.id) ? c.copyWith(groupId: newGroupId) : c)
        .toList();
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(clips: nextClips),
      label: 'Group clips',
    ));
    return true;
  }

  bool groupSelectedClips() =>
      groupClips(ref.read(playbackProvider).selectedClipIds);

  /// Ungroups the specified clips (and all members sharing their `groupId`) on
  /// unlocked tracks without disturbing A/V links (`linkedGroupId`) or J/L cuts.
  bool ungroupClips(Set<String> clipIds) {
    if (clipIds.isEmpty) return false;
    final isRu = ref.read(settingsProvider).language.name == 'ru';
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();

    final groupIds = <String>{};
    for (final id in clipIds) {
      final c = state.project.clipById(id);
      if (c?.groupId != null && c!.groupId!.isNotEmpty) {
        groupIds.add(c.groupId!);
      }
    }
    if (groupIds.isEmpty) return false;

    final affectedClips = state.project.clips
        .where((c) => c.groupId != null && groupIds.contains(c.groupId))
        .toList();
    if (affectedClips.any((c) => lockedTrackIds.contains(c.trackId))) {
      setErrorBanner(
        isRu
            ? 'Невозможно разгруппировать клипы: дорожка группы заблокирована.'
            : 'Cannot ungroup clips: a track in the group is locked.',
      );
      return false;
    }

    final affectedIds = affectedClips.map((c) => c.id).toSet();
    final nextClips = state.project.clips
        .map((c) =>
            affectedIds.contains(c.id) ? c.copyWith(clearGroupId: true) : c)
        .toList();
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(clips: nextClips),
      label: 'Ungroup clips',
    ));
    return true;
  }

  bool ungroupSelectedClips() =>
      ungroupClips(ref.read(playbackProvider).selectedClipIds);

  /// Selects all clips belonging to the same user group (`groupId`) as [clipId]
  /// (or the current selection) on unlocked tracks.
  Set<String> selectGroup({String? clipId}) {
    final seeds = clipId != null
        ? <String>{clipId}
        : ref.read(playbackProvider).selectedClipIds;
    if (seeds.isEmpty) return const <String>{};
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final selectedIds = <String>[];
    for (final id in seeds) {
      final seed = state.project.clipById(id);
      if (seed == null) continue;
      final members = RippleEditRules.resolveClipGroup(
        state.project,
        seed,
        includeLinkedAv: false,
      );
      for (final m in members) {
        if (!lockedTrackIds.contains(m.trackId) &&
            !selectedIds.contains(m.id)) {
          selectedIds.add(m.id);
        }
      }
    }
    if (selectedIds.isNotEmpty) {
      ref.read(playbackProvider.notifier).selectAllClips(selectedIds);
    }
    return selectedIds.toSet();
  }

  /// Selects all clips on unlocked tracks in [trackIds] whose timeline interval
  /// intersects `[startUs, endUs]` (used by timeline marquee selection).
  Set<String> selectClipsInRect({
    required int startUs,
    required int endUs,
    required Set<String> trackIds,
    bool additive = false,
    Set<String> baseSelection = const <String>{},
  }) {
    final loUs = min(startUs, endUs);
    final hiUs = max(startUs, endUs);
    final unlockedTracks = state.project.tracks
        .where((t) => !t.locked && trackIds.contains(t.id))
        .map((t) => t.id)
        .toSet();
    final hits = <String>[
      if (additive) ...baseSelection,
    ];
    for (final c in state.project.clips) {
      if (!unlockedTracks.contains(c.trackId)) continue;
      final intersects = c.timelineEndUs >= loUs && c.timelineStartUs <= hiUs;
      if (intersects && !hits.contains(c.id)) {
        hits.add(c.id);
      }
    }
    ref.read(playbackProvider.notifier).selectAllClips(hits);
    return hits.toSet();
  }

  TimelineMarker addMarker({
    int? positionUs,
    String label = '',
    int colorValue = 0xFFF59E0B,
  }) {
    final rawPos =
        positionUs ?? ref.read(playbackProvider.notifier).playheadUs.value;
    final posUs = state.project.fps.snapToFrameUs(rawPos < 0 ? 0 : rawPos);
    final marker = TimelineMarker(
      id: _newId(),
      positionUs: posUs,
      label: label,
      colorValue: colorValue,
    );
    final nextMarkers = [...state.project.markers, marker]
      ..sort((a, b) => a.positionUs.compareTo(b.positionUs));
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(
        markers: nextMarkers,
      ),
      label: 'Add marker',
    ));
    return marker;
  }

  void removeMarker(String markerId) {
    if (!state.project.markers.any((m) => m.id == markerId)) return;
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(
        markers:
            state.project.markers.where((m) => m.id != markerId).toList(),
      ),
      label: 'Remove marker',
    ));
  }

  bool removeMarkerAtPlayhead() {
    if (state.project.markers.isEmpty) return false;
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final toleranceUs = max(1000, state.project.fps.frameDurationUs);
    TimelineMarker? target;
    var bestDist = toleranceUs + 1;
    for (final m in state.project.markers) {
      final d = (m.positionUs - playhead).abs();
      if (d <= toleranceUs && d < bestDist) {
        bestDist = d;
        target = m;
      }
    }
    if (target == null) return false;
    removeMarker(target.id);
    return true;
  }

  bool renameMarker(String markerId, String newLabel, {int? colorValue}) {
    final idx = state.project.markers.indexWhere((m) => m.id == markerId);
    if (idx < 0) return false;
    final current = state.project.markers[idx];
    final updated = current.copyWith(
      label: newLabel.trim(),
      colorValue: colorValue ?? current.colorValue,
    );
    if (updated.label == current.label &&
        updated.colorValue == current.colorValue) {
      return true;
    }
    final nextMarkers = [...state.project.markers];
    nextMarkers[idx] = updated;
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(markers: nextMarkers),
      label: 'Rename marker',
    ));
    return true;
  }

  TimelineMarker? seekToNextMarker() {
    if (state.project.markers.isEmpty) return null;
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final sorted = [...state.project.markers]
      ..sort((a, b) => a.positionUs.compareTo(b.positionUs));
    final next = sorted.where((m) => m.positionUs > playhead + 500).firstOrNull;
    if (next == null) return null;
    ref.read(playbackProvider.notifier).seekUs(next.positionUs);
    return next;
  }

  TimelineMarker? seekToPreviousMarker() {
    if (state.project.markers.isEmpty) return null;
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final sorted = [...state.project.markers]
      ..sort((a, b) => a.positionUs.compareTo(b.positionUs));
    final prev =
        sorted.where((m) => m.positionUs < playhead - 500).lastOrNull;
    if (prev == null) return null;
    ref.read(playbackProvider.notifier).seekUs(prev.positionUs);
    return prev;
  }

  void duplicateSelectedClip() => duplicateSelectedClips();

  void duplicateSelectedClips() {
    final selection = ref.read(playbackProvider).selectedClipIds;
    final clips = state.project.clips
        .where((c) => selection.contains(c.id))
        .toList()
      ..sort((a, b) => a.timelineStartUs.compareTo(b.timelineStartUs));
    if (clips.isEmpty) return;
    final minStart = clips.first.timelineStartUs;
    final maxEnd = clips
        .map((c) => c.timelineEndUs)
        .reduce((a, b) => a > b ? a : b);
    var offset = maxEnd - minStart;
    if (offset <= 0) offset = state.project.fps.frameDurationUs;

    final remappedGroups = <String, String>{};
    final remappedLinks = <String, String>{};
    final commands = <EditorCommand>[];
    final newIds = <String>[];
    for (final clip in clips) {
      final track =
          state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
      if (track?.locked ?? false) continue;
      final nextGroupId = clip.groupId != null
          ? remappedGroups.putIfAbsent(clip.groupId!, _newId)
          : null;
      final nextLinkId = clip.linkedGroupId != null
          ? remappedLinks.putIfAbsent(clip.linkedGroupId!, _newId)
          : null;
      final copy = clip.copyWith(
        id: _newId(),
        timelineStartUs: max(0, clip.timelineStartUs + offset),
        groupId: nextGroupId,
        clearGroupId: nextGroupId == null,
        linkedGroupId: nextLinkId,
        clearLinkedGroupId: nextLinkId == null,
      );
      commands.add(AddClipCommand(copy));
      newIds.add(copy.id);
    }
    if (commands.isEmpty) return;
    _executeCommand(BatchEditorCommand(
      commands: commands,
      label: commands.length == 1 ? 'Duplicate clip' : 'Duplicate clips',
    ));
    ref.read(playbackProvider.notifier).selectAllClips(newIds);
  }

  List<TimelineClip> _clipboard = const [];

  void copySelectedClips() {
    final selection = ref.read(playbackProvider).selectedClipIds;
    _clipboard = state.project.clips
        .where((c) => selection.contains(c.id))
        .toList(growable: false);
  }

  void cutSelectedClips() {
    copySelectedClips();
    deleteSelectedClips();
  }

  void pasteClipsAtPlayhead() {
    if (_clipboard.isEmpty) return;
    final playheadUs = ref.read(playbackProvider.notifier).playheadUs.value;
    final minStart = _clipboard
        .map((c) => c.timelineStartUs)
        .reduce((a, b) => a < b ? a : b);
    final remappedGroups = <String, String>{};
    final remappedLinks = <String, String>{};
    final commands = <EditorCommand>[];
    final newIds = <String>[];
    for (final source in _clipboard) {
      TimelineTrack? target =
          state.project.tracks.where((t) => t.id == source.trackId).firstOrNull;
      if (target == null ||
          target.locked ||
          !_isClipCompatibleWithTrack(source.kind, target.kind)) {
        target = state.project.tracks
            .where((t) =>
                !t.locked &&
                _isClipCompatibleWithTrack(source.kind, t.kind))
            .firstOrNull;
      }
      if (target == null) continue;
      final start = max(
        0,
        playheadUs + (source.timelineStartUs - minStart),
      );
      final nextGroupId = source.groupId != null
          ? remappedGroups.putIfAbsent(source.groupId!, _newId)
          : null;
      final nextLinkId = source.linkedGroupId != null
          ? remappedLinks.putIfAbsent(source.linkedGroupId!, _newId)
          : null;
      final copy = source.copyWith(
        id: _newId(),
        trackId: target.id,
        timelineStartUs: start,
        groupId: nextGroupId,
        clearGroupId: nextGroupId == null,
        linkedGroupId: nextLinkId,
        clearLinkedGroupId: nextLinkId == null,
      );
      commands.add(AddClipCommand(copy));
      newIds.add(copy.id);
    }
    if (commands.isEmpty) return;
    _executeCommand(BatchEditorCommand(
      commands: commands,
      label: commands.length == 1 ? 'Paste clip' : 'Paste clips',
    ));
    ref.read(playbackProvider.notifier).selectAllClips(newIds);
  }

  void moveSelectedClipsToPlayhead() {
    final selection = ref.read(playbackProvider).selectedClipIds;
    final expandedById = <String, TimelineClip>{};
    for (final id in selection) {
      final seed = state.project.clipById(id);
      if (seed == null) continue;
      final group = RippleEditRules.resolveClipGroup(
        state.project,
        seed,
        includeLinkedAv: true,
      );
      for (final m in group) {
        expandedById[m.id] = m;
      }
    }
    final clips = expandedById.values.toList(growable: false);
    if (clips.isEmpty) return;
    final minStart = clips
        .map((c) => c.timelineStartUs)
        .reduce((a, b) => a < b ? a : b);
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final targets = <String, ({String trackId, int startUs})>{};
    for (final clip in clips) {
      targets[clip.id] = (
        trackId: clip.trackId,
        startUs: max(0, playhead + (clip.timelineStartUs - minStart)),
      );
    }
    moveSelectedClips(targets, expandGroups: false);
  }

  /// Moves all selected clips by frame-accurate targets as one undoable edit.
  /// When [expandGroups] is true (default), moving any member of a `groupId`
  /// group or linked A/V pair automatically moves all other members of that
  /// group while preserving their relative timeline offsets and protecting
  /// locked tracks.
  void moveSelectedClips(
    Map<String, ({String trackId, int startUs})> targets, {
    bool expandGroups = true,
  }) {
    if (targets.isEmpty) return;
    final lockedTrackIds = state.project.tracks
        .where((t) => t.locked)
        .map((t) => t.id)
        .toSet();
    final effectiveTargets =
        Map<String, ({String trackId, int startUs})>.from(targets);

    if (expandGroups) {
      final blockedIds = <String>{};
      for (final entry in targets.entries) {
        final seed = state.project.clipById(entry.key);
        if (seed == null) continue;
        final group = RippleEditRules.resolveClipGroup(
          state.project,
          seed,
          includeLinkedAv: true,
        );
        if (group.length <= 1) continue;

        if (group.any((m) => lockedTrackIds.contains(m.trackId))) {
          for (final m in group) {
            blockedIds.add(m.id);
          }
          final isRu = ref.read(settingsProvider).language.name == 'ru';
          setErrorBanner(
            isRu
                ? 'Невозможно переместить группу: одна из дорожек заблокирована.'
                : 'Cannot move group: a member track is locked.',
          );
          continue;
        }

        final minStartUs = group.map((m) => m.timelineStartUs).reduce(min);
        final rawDeltaUs = entry.value.startUs - seed.timelineStartUs;
        final effectiveDeltaUs = max(-minStartUs, rawDeltaUs);
        final srcIdx =
            state.project.tracks.indexWhere((t) => t.id == seed.trackId);
        final dstIdx =
            state.project.tracks.indexWhere((t) => t.id == entry.value.trackId);
        final trackDelta =
            (srcIdx >= 0 && dstIdx >= 0) ? (dstIdx - srcIdx) : 0;

        for (final m in group) {
          if (effectiveTargets.containsKey(m.id)) {
            final curTarget = effectiveTargets[m.id]!;
            effectiveTargets[m.id] = (
              trackId: curTarget.trackId,
              startUs: max(0, m.timelineStartUs + effectiveDeltaUs),
            );
            continue;
          }
          var nextTrackId = m.trackId;
          if (trackDelta != 0) {
            final mIdx =
                state.project.tracks.indexWhere((t) => t.id == m.trackId);
            final candIdx = mIdx + trackDelta;
            if (mIdx >= 0 &&
                candIdx >= 0 &&
                candIdx < state.project.tracks.length) {
              final candTrack = state.project.tracks[candIdx];
              if (!candTrack.locked &&
                  _isClipCompatibleWithTrack(m.kind, candTrack.kind)) {
                nextTrackId = candTrack.id;
              }
            }
          }
          effectiveTargets[m.id] = (
            trackId: nextTrackId,
            startUs: max(0, m.timelineStartUs + effectiveDeltaUs),
          );
        }
      }
      for (final id in blockedIds) {
        effectiveTargets.remove(id);
      }
    }

    final commands = <EditorCommand>[];
    for (final entry in effectiveTargets.entries) {
      final clip = state.project.clipById(entry.key);
      if (clip == null) continue;
      if (lockedTrackIds.contains(clip.trackId)) continue;
      final targetTrack = state.project.tracks
          .where((t) => t.id == entry.value.trackId)
          .firstOrNull;
      if (targetTrack == null ||
          targetTrack.locked ||
          !_isClipCompatibleWithTrack(clip.kind, targetTrack.kind)) {
        continue;
      }
      final start = max(0, entry.value.startUs);
      if (clip.trackId == targetTrack.id && clip.timelineStartUs == start) {
        continue;
      }
      commands.add(MoveClipCommand(
        clipId: clip.id,
        oldTrackId: clip.trackId,
        oldStartUs: clip.timelineStartUs,
        newTrackId: targetTrack.id,
        newStartUs: start,
      ));
    }
    if (commands.isEmpty) return;
    _executeCommand(BatchEditorCommand(
      commands: commands,
      label: commands.length == 1 ? 'Move clip' : 'Move clips',
    ));
  }

  void deleteTracks(Set<String> trackIds) {
    final removable = state.project.tracks
        .where((t) => trackIds.contains(t.id) && !t.locked)
        .toList();
    if (removable.isEmpty) return;
    final removed = removable.map((t) => t.id).toSet();
    final nextTracks = state.project.tracks
        .where((t) => !removed.contains(t.id))
        .toList();
    for (var i = 0; i < nextTracks.length; i++) {
      nextTracks[i] = nextTracks[i].copyWith(order: i);
    }
    final next = state.project.copyWith(
      tracks: nextTracks,
      clips:
          state.project.clips.where((c) => !removed.contains(c.trackId)).toList(),
    );
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: next,
      label: removable.length == 1 ? 'Delete track' : 'Delete tracks',
    ));
    ref.read(playbackProvider.notifier).selectTrack(null);
    ref.read(playbackProvider.notifier).selectClip(null);
  }

  void duplicateTracks(Set<String> trackIds) {
    final sources =
        state.project.tracks.where((t) => trackIds.contains(t.id)).toList();
    if (sources.isEmpty) return;
    final copiedTrackIds = <String>[];
    final newTracks = <TimelineTrack>[];
    final newClips = <TimelineClip>[];
    for (final track in state.project.tracks) {
      newTracks.add(track);
      if (!trackIds.contains(track.id)) continue;
      final copy = TimelineTrack(
        id: _newId(),
        name: '${track.name} Copy',
        kind: track.kind,
        order: 0,
        muted: track.muted,
        hidden: track.hidden,
        volume: track.volume,
      );
      copiedTrackIds.add(copy.id);
      newTracks.add(copy);
      final sourceClips =
          state.project.clips.where((c) => c.trackId == track.id).toList();
      for (final clip in sourceClips) {
        newClips.add(clip.copyWith(id: _newId(), trackId: copy.id));
      }
    }
    for (var i = 0; i < newTracks.length; i++) {
      newTracks[i] = newTracks[i].copyWith(order: i);
    }
    final next = state.project.copyWith(
      tracks: newTracks,
      clips: [...state.project.clips, ...newClips],
    );
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: next,
      label: sources.length == 1 ? 'Duplicate track' : 'Duplicate tracks',
    ));
    final playback = ref.read(playbackProvider.notifier);
    if (copiedTrackIds.length == 1) {
      playback.selectTrack(copiedTrackIds.first);
    }
  }

  void reorderTrack(String sourceId, String targetId) {
    final tracks = [...state.project.tracks];
    final from = tracks.indexWhere((t) => t.id == sourceId);
    final to = tracks.indexWhere((t) => t.id == targetId);
    if (from < 0 || to < 0 || from == to) return;
    final moved = tracks.removeAt(from);
    tracks.insert(to, moved);
    for (var i = 0; i < tracks.length; i++) {
      tracks[i] = tracks[i].copyWith(order: i);
    }
    _executeCommand(ReplaceProjectSnapshotCommand(
      before: state.project,
      after: state.project.copyWith(tracks: tracks),
      label: 'Reorder tracks',
    ));
  }

  void selectAllTimelineClips() {
    final unlocked = state.project.tracks
        .where((t) => !t.locked)
        .map((t) => t.id)
        .toSet();
    final ordered = [...state.project.clips]
      ..sort((a, b) {
        final ta = state.project.tracks
            .where((t) => t.id == a.trackId)
            .firstOrNull
            ?.order ??
            0;
        final tb = state.project.tracks
            .where((t) => t.id == b.trackId)
            .firstOrNull
            ?.order ??
            0;
        final cmp = ta.compareTo(tb);
        return cmp != 0 ? cmp : a.timelineStartUs.compareTo(b.timelineStartUs);
      });
    ref.read(playbackProvider.notifier).selectAllClips(
          ordered
              .where((c) => unlocked.contains(c.trackId))
              .map((c) => c.id)
              .toList(),
        );
  }

  void updateClip(TimelineClip updated, {String? description}) {
    final before = state.project.clipById(updated.id);
    if (before == null || before == updated) return;
    _executeCommand(
      UpdateClipCommand(
          before: before, after: updated, description: description),
    );
  }

  void previewClipTransient(TimelineClip updated) {
    final prev = state.project.clipById(updated.id);
    _previewActive = true;
    _replaceClipInState(updated);
    _schedulePreviewSync(updated, baseline: prev);
  }

  bool get isPreviewDragActive => _previewDragBefore != null;

  /// Starts a preview-surface drag gesture on [clipId]: intermediate positions
  /// update the engine at most once per frame through the lightweight
  /// transform FFI path without full JSON serialization or rebuilding settled
  /// panels; release commits one Undo step with full sync, Esc cancels.
  bool beginPreviewDrag(String clipId) {
    if (_previewDragBefore != null) commitPreviewDrag();
    final clip = _editableClip(clipId);
    if (clip == null) return false;
    _previewDragBefore = clip;
    _previewSettled = state;
    _previewActive = true;
    _previewSentToEngine = false;
    return true;
  }

  /// Updates the clip during an active preview-surface drag without adding an
  /// Undo step. Engine updates are coalesced to at most once per UI frame.
  void updatePreviewDrag(TimelineClip updated) {
    final before = _previewDragBefore;
    if (before == null || before.id != updated.id) return;
    _replaceClipInState(updated);
    _schedulePreviewSync(updated, baseline: before);
  }

  /// Ends the preview-surface drag as a single Undo step and performs a full
  /// timeline sync on release.
  bool commitPreviewDrag({String? description}) {
    final before = _previewDragBefore;
    if (before == null) return false;
    _previewDragBefore = null;
    _previewSettled = null;
    _previewActive = false;
    final hadPendingSync = _cancelPreviewSync();
    final sentToEngine = _previewSentToEngine;
    _previewSentToEngine = false;
    final current = state.project.clipById(before.id);
    final unchanged = current == null ||
        identical(current, before) ||
        (_onlyBaseTransformChanged(before, current) &&
            _sameBaseTransform(before.transform, current.transform));
    if (unchanged) {
      if (current != null && !identical(current, before)) {
        _replaceClipInState(before);
      } else {
        // Panels held back during the drag catch up.
        state = state.copyWith();
      }
      if (hadPendingSync || sentToEngine) {
        _syncEngine();
      }
      _scheduleAutosave();
      return false;
    }
    commitClipUpdate(
      before,
      current,
      description: description ?? 'Reposition clip',
    );
    return true;
  }

  /// Rolls back an active preview-surface drag (e.g. Esc) without creating an
  /// Undo step and performs a full engine sync to restore the original frame.
  void cancelPreviewDrag() {
    final before = _previewDragBefore;
    if (before == null) return;
    _previewDragBefore = null;
    _previewSettled = null;
    _previewActive = false;
    _cancelPreviewSync();
    _previewSentToEngine = false;
    _replaceClipInState(before);
    _syncEngine();
    _scheduleAutosave();
  }

  void commitClipUpdate(
    TimelineClip before,
    TimelineClip after, {
    String? description,
  }) {
    _cancelPreviewSync();
    _previewDragBefore = null;
    _previewSettled = null;
    _previewActive = false;
    final sentToEngine = _previewSentToEngine;
    _previewSentToEngine = false;
    if (before == after) {
      if (sentToEngine) _syncEngine();
      // Nothing changed, but an autosave may have waited for the gesture.
      _scheduleAutosave();
      return;
    }
    _executeCommand(
      UpdateClipCommand(before: before, after: after, description: description),
    );
  }

  SchedulerBinding? _tryScheduler() {
    try {
      return SchedulerBinding.instance;
    } catch (_) {
      return null;
    }
  }

  void _schedulePreviewSync(TimelineClip updated, {TimelineClip? baseline}) {
    _pendingPreviewClip = updated;
    _pendingPreviewBaseline ??= baseline;
    final scheduler = _tryScheduler();
    if (scheduler == null) {
      final clip = _pendingPreviewClip!;
      final base = _pendingPreviewBaseline;
      _pendingPreviewClip = null;
      _pendingPreviewBaseline = null;
      _flushPreviewClipToEngine(clip, base);
      return;
    }
    if (_previewSyncFrameId != null) return;
    _previewSyncFrameId = scheduler.scheduleFrameCallback((_) {
      _previewSyncFrameId = null;
      final clip = _pendingPreviewClip;
      final base = _pendingPreviewBaseline;
      _pendingPreviewClip = null;
      _pendingPreviewBaseline = null;
      if (clip != null) {
        _flushPreviewClipToEngine(clip, base);
      }
    });
    scheduler.ensureVisualUpdate();
  }

  bool _cancelPreviewSync() {
    final id = _previewSyncFrameId;
    final hadPending = id != null || _pendingPreviewClip != null;
    _previewSyncFrameId = null;
    _pendingPreviewClip = null;
    _pendingPreviewBaseline = null;
    if (id != null) {
      _tryScheduler()?.cancelFrameCallbackWithId(id);
    }
    return hadPending;
  }

  void _flushPreviewClipToEngine(TimelineClip clip, TimelineClip? baseline) {
    if (!ref.mounted) return;
    if (baseline != null && _onlyBaseTransformChanged(baseline, clip)) {
      debugEngineTransformPreviewCount++;
      _previewSentToEngine = true;
      final engine = ref.read(engineControllerProvider);
      if (!engine.isNativeReady) return;
      if (engine.previewClipTransform(clip.id, clip.transform)) {
        return;
      }
    }
    _syncEngine();
  }

  static bool _onlyBaseTransformChanged(TimelineClip a, TimelineClip b) {
    return a.id == b.id &&
        a.trackId == b.trackId &&
        a.kind == b.kind &&
        a.name == b.name &&
        a.assetId == b.assetId &&
        a.timelineStartUs == b.timelineStartUs &&
        a.durationUs == b.durationUs &&
        a.sourceInUs == b.sourceInUs &&
        a.maxSourceDurationUs == b.maxSourceDurationUs &&
        a.speed == b.speed &&
        a.volume == b.volume &&
        a.videoOnly == b.videoOnly &&
        a.fadeInUs == b.fadeInUs &&
        a.fadeOutUs == b.fadeOutUs &&
        identical(a.crop, b.crop) &&
        identical(a.placement, b.placement) &&
        identical(a.effects, b.effects) &&
        identical(a.transitionIn, b.transitionIn) &&
        identical(a.transitionOut, b.transitionOut) &&
        identical(a.textData, b.textData) &&
        a.linkedGroupId == b.linkedGroupId &&
        a.unlinked == b.unlinked &&
        a.groupId == b.groupId &&
        identical(a.transform.posXTrack, b.transform.posXTrack) &&
        identical(a.transform.posYTrack, b.transform.posYTrack) &&
        identical(a.transform.scaleXTrack, b.transform.scaleXTrack) &&
        identical(a.transform.scaleYTrack, b.transform.scaleYTrack) &&
        identical(a.transform.rotationTrack, b.transform.rotationTrack) &&
        identical(a.transform.opacityTrack, b.transform.opacityTrack);
  }

  static bool _sameBaseTransform(ClipTransform a, ClipTransform b) =>
      a.posX == b.posX &&
      a.posY == b.posY &&
      a.scaleX == b.scaleX &&
      a.scaleY == b.scaleY &&
      a.rotationDeg == b.rotationDeg &&
      a.opacity == b.opacity;

  /// Computes a frame-snapped (for video/image/text clips) clip-local offset in
  /// `[0, clip.durationUs]` for [atTimelineUs] (defaulting to current playhead).
  int clipLocalOffsetAtPlayheadUs(
    TimelineClip clip, {
    int? atTimelineUs,
    bool snapToFrame = true,
  }) {
    final timelineUs =
        atTimelineUs ?? ref.read(playbackProvider.notifier).playheadUs.value;
    final rawLocal = (timelineUs - clip.timelineStartUs).clamp(0, clip.durationUs);
    if (snapToFrame && clip.kind != ClipKind.audio) {
      return state.project.fps
          .snapToFrameUs(rawLocal)
          .clamp(0, clip.durationUs);
    }
    return rawLocal;
  }

  int get keyframeMatchToleranceUs =>
      max(500, state.project.fps.frameDurationUs ~/ 2);

  /// Produces an updated [TimelineClip] after changing [param] to [value] at
  /// the playhead:
  /// - If [param]'s track is NOT actively keyframed (`!track.isActive`), only
  ///   updates the static base value on `clip.transform` (never auto-creates
  ///   keyframes during normal property editing).
  /// - If [param]'s track IS actively keyframed (`track.isActive`), updates or
  ///   inserts the keyframe at the current playhead offset.
  TimelineClip applyTransformValueAtPlayhead(
    TimelineClip clip,
    TransformParam param,
    double value, {
    int? atLocalOffsetUs,
  }) {
    final track = clip.transform.trackFor(param);
    if (!track.isActive) {
      return clip.copyWith(
        transform: clip.transform.withBaseValue(param, value),
      );
    }
    final localUs = atLocalOffsetUs ?? clipLocalOffsetAtPlayheadUs(clip);
    final toleranceUs = keyframeMatchToleranceUs;
    final existing = track.keyframeAt(localUs, toleranceUs: toleranceUs);
    final prev = track.previousKeyframeBefore(localUs, toleranceUs: toleranceUs);
    final KeyframeTrack nextTrack;
    if (existing != null) {
      // Keeps the key's handles and tangent mode.
      nextTrack = track
          .upsertKeyframe(existing.copyWith(value: value),
              dedupToleranceUs: toleranceUs)
          .recomputeAutoTangents();
    } else if (prev?.interpolation == KeyframeInterpolation.bezier) {
      nextTrack = _insertKeyOnCurve(track, localUs, value: value);
    } else {
      nextTrack = track
          .upsertKeyframe(
            KeyframePoint(
              id: _newId(),
              offsetUs: localUs,
              value: value,
              interpolation:
                  prev?.interpolation ?? KeyframeInterpolation.linear,
            ),
            dedupToleranceUs: toleranceUs,
          )
          .recomputeAutoTangents();
    }
    var nextTransform = clip.transform
        .withTrack(param, nextTrack)
        .withBaseValue(param, value);
    return clip.copyWith(transform: nextTransform);
  }

  /// Produces an updated [TimelineClip] with [newSpeed], rescaling duration and
  /// all keyframe offsets proportionally.
  TimelineClip applyClipSpeedChange(TimelineClip clip, double newSpeed) {
    final newDur = ((clip.durationUs * clip.speed) / newSpeed)
        .round()
        .clamp(80000, 3600000000);
    final nextTransform = clip.transform.hasAnyKeyframes
        ? clip.transform.rescaleKeyframesForSpeed(
            oldSpeed: clip.speed,
            newSpeed: newSpeed,
            maxDurationUs: newDur,
            snapOffset: clip.kind == ClipKind.audio
                ? null
                : state.project.fps.snapToFrameUs,
          )
        : clip.transform;
    return clip.copyWith(
      speed: newSpeed,
      durationUs: newDur,
      transform: nextTransform,
    );
  }

  /// Adds or updates a keyframe on [clipId] for [param] at [offsetUs]
  /// (defaulting to the current playhead position relative to the clip) as a
  /// single undoable command.
  KeyframePoint? addOrUpdateKeyframe(
    String clipId,
    TransformParam param, {
    int? offsetUs,
    double? value,
    KeyframeInterpolation? interpolation,
  }) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return null;
    final trackModel =
        state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
    if (trackModel?.locked ?? false) return null;

    final int localOffsetUs;
    if (offsetUs != null) {
      final clamped = offsetUs.clamp(0, clip.durationUs);
      localOffsetUs = clip.kind == ClipKind.audio
          ? clamped
          : state.project.fps.snapToFrameUs(clamped).clamp(0, clip.durationUs);
    } else {
      localOffsetUs = clipLocalOffsetAtPlayheadUs(clip);
    }

    final toleranceUs = keyframeMatchToleranceUs;
    final kfTrack = clip.transform.trackFor(param);
    final existing =
        kfTrack.keyframeAt(localOffsetUs, toleranceUs: toleranceUs);
    final effectiveValue =
        value ?? clip.transform.evaluateParamAt(param, localOffsetUs);
    final effectiveInterp = interpolation ??
        existing?.interpolation ??
        KeyframeInterpolation.linear;
    final prev =
        kfTrack.previousKeyframeBefore(localOffsetUs, toleranceUs: toleranceUs);
    final KeyframePoint point;
    final KeyframeTrack nextTrack;
    if (existing == null &&
        prev?.interpolation == KeyframeInterpolation.bezier &&
        (interpolation == null ||
            interpolation == KeyframeInterpolation.bezier)) {
      // Inside (or right after) a bezier segment: split it exactly so the
      // curve keeps its shape; an explicit value then moves the new key.
      final id = _newId();
      nextTrack = _insertKeyOnCurve(
        kfTrack.copyWith(enabled: true),
        localOffsetUs,
        id: id,
        value: value,
      );
      point = nextTrack.keyframes.firstWhere((k) => k.id == id);
    } else {
      point = existing != null
          ? existing.copyWith(
              value: effectiveValue, interpolation: effectiveInterp)
          : KeyframePoint(
              id: _newId(),
              offsetUs: localOffsetUs,
              value: effectiveValue,
              interpolation: effectiveInterp,
            );
      nextTrack = kfTrack
          .copyWith(enabled: true)
          .upsertKeyframe(point, dedupToleranceUs: toleranceUs)
          .recomputeAutoTangents();
    }
    final nextTransform = clip.transform
        .withTrack(param, nextTrack)
        .withBaseValue(param, effectiveValue);
    updateClip(
      clip.copyWith(transform: nextTransform),
      description: existing == null ? 'Add keyframe' : 'Update keyframe',
    );
    return nextTrack.keyframeAt(point.offsetUs, toleranceUs: toleranceUs) ??
        point;
  }

  /// Removes a keyframe on [clipId] for [param] by [keyframeId] or [offsetUs]
  /// (defaulting to the current playhead position) as one undoable command.
  bool removeKeyframe(
    String clipId,
    TransformParam param, {
    String? keyframeId,
    int? offsetUs,
  }) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return false;
    final trackModel =
        state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
    if (trackModel?.locked ?? false) return false;

    final kfTrack = clip.transform.trackFor(param);
    if (kfTrack.isEmpty) return false;
    final KeyframeTrack nextTrack;
    if (keyframeId != null) {
      nextTrack = kfTrack.removeById(keyframeId);
    } else {
      final localUs = offsetUs ?? clipLocalOffsetAtPlayheadUs(clip);
      nextTrack = kfTrack.removeAtOffset(
        localUs,
        toleranceUs: keyframeMatchToleranceUs,
      );
    }
    if (nextTrack == kfTrack) return false;
    // Neighbours keep their handles as they are; `auto` keys adapt.
    updateClip(
      clip.copyWith(
        transform: clip.transform
            .withTrack(param, nextTrack.recomputeAutoTangents()),
      ),
      description: 'Remove keyframe',
    );
    return true;
  }

  /// Toggles a keyframe at the current playhead position for [param]:
  /// removes it if one exists at the playhead, or adds one with the current
  /// evaluated value if none exists. Without [interpolation] a key added
  /// inside a bezier segment splits it exactly; elsewhere it is linear.
  bool toggleKeyframeAtPlayhead(
    String clipId,
    TransformParam param, {
    KeyframeInterpolation? interpolation,
  }) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return false;
    final localUs = clipLocalOffsetAtPlayheadUs(clip);
    final kfTrack = clip.transform.trackFor(param);
    final existing = kfTrack.keyframeAt(
      localUs,
      toleranceUs: keyframeMatchToleranceUs,
    );
    if (existing != null) {
      return removeKeyframe(clipId, param, keyframeId: existing.id);
    }
    return addOrUpdateKeyframe(
          clipId,
          param,
          offsetUs: localUs,
          interpolation: interpolation,
        ) !=
        null;
  }

  /// Changes the interpolation curve of the keyframe on [clipId] for [param]
  /// at [keyframeId] or [offsetUs] (defaulting to the playhead position).
  bool setKeyframeInterpolation(
    String clipId,
    TransformParam param,
    KeyframeInterpolation interpolation, {
    String? keyframeId,
    int? offsetUs,
  }) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return false;
    final trackModel =
        state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
    if (trackModel?.locked ?? false) return false;

    final kfTrack = clip.transform.trackFor(param);
    final KeyframePoint? target;
    if (keyframeId != null) {
      target = kfTrack.keyframes.where((k) => k.id == keyframeId).firstOrNull;
    } else {
      final localUs = offsetUs ?? clipLocalOffsetAtPlayheadUs(clip);
      target = kfTrack.keyframeAt(
        localUs,
        toleranceUs: keyframeMatchToleranceUs,
      );
    }
    if (target == null) return false;
    if (target.interpolation == interpolation) return true;
    // Bezier is converted from the preset exactly (no jump in the curve).
    final nextTrack = kfTrack.withInterpolation(target.id, interpolation);
    updateClip(
      clip.copyWith(transform: clip.transform.withTrack(param, nextTrack)),
      description: 'Change keyframe interpolation',
    );
    return true;
  }

  /// Enables or disables keyframe animation for [param] on [clipId].
  bool toggleParamAnimationEnabled(
    String clipId,
    TransformParam param, {
    bool? enabled,
  }) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return false;
    final trackModel =
        state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
    if (trackModel?.locked ?? false) return false;

    final kfTrack = clip.transform.trackFor(param);
    final nextEnabled = enabled ?? !kfTrack.enabled;
    var nextTrack = kfTrack.copyWith(enabled: nextEnabled);
    if (nextEnabled && nextTrack.isEmpty) {
      final localUs = clipLocalOffsetAtPlayheadUs(clip);
      nextTrack = nextTrack.upsertKeyframe(
        KeyframePoint(
          id: _newId(),
          offsetUs: localUs,
          value: clip.transform.baseValueFor(param),
        ),
      );
    }
    updateClip(
      clip.copyWith(transform: clip.transform.withTrack(param, nextTrack)),
      description:
          nextEnabled ? 'Enable parameter animation' : 'Disable parameter animation',
    );
    return true;
  }

  /// Inserts a key at [localUs] without changing [track]'s curve
  /// ([KeyframeTrack.insertPreservingCurve]); a given [value] then moves the
  /// new key, and `auto` keys are recomputed.
  KeyframeTrack _insertKeyOnCurve(
    KeyframeTrack track,
    int localUs, {
    String? id,
    double? value,
  }) {
    final newId = id ?? _newId();
    var next = track.insertPreservingCurve(localUs, id: newId);
    if (value != null) next = next.withMovedKey(newId, value: value);
    return next.recomputeAutoTangents();
  }

  /// Clip [clipId] when it exists and its track is not locked.
  TimelineClip? _editableClip(String clipId) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return null;
    final trackModel =
        state.project.tracks.where((t) => t.id == clip.trackId).firstOrNull;
    if (trackModel?.locked ?? false) return null;
    return clip;
  }

  /// [clip] with [edit] applied to [param]'s keyframe track, or `null` when
  /// [keyframeId] is not on that track.
  TimelineClip? _withTrackEdit(
    TimelineClip clip,
    TransformParam param,
    String keyframeId,
    KeyframeTrack Function(KeyframeTrack track) edit,
  ) {
    final track = clip.transform.trackFor(param);
    if (!track.keyframes.any((k) => k.id == keyframeId)) return null;
    return clip.copyWith(
      transform: clip.transform.withTrack(param, edit(track)),
    );
  }

  bool _commitTrackEdit(
    String clipId,
    TransformParam param,
    String keyframeId,
    KeyframeTrack Function(KeyframeTrack track) edit,
    String description,
  ) {
    final clip = _editableClip(clipId);
    if (clip == null) return false;
    final next = _withTrackEdit(clip, param, keyframeId, edit);
    if (next == null) return false;
    updateClip(next, description: description);
    return true;
  }

  /// [clip] with keyframe [keyframeId] of [param] moved to [offsetUs]
  /// (clamped to the clip, frame-snapped except for audio, kept between its
  /// neighbours) and/or set to [value]. Pure: for gestures use with
  /// [updateKeyframeGesture]; `null` when the key does not exist.
  TimelineClip? withKeyframeMoved(
    TimelineClip clip,
    TransformParam param,
    String keyframeId, {
    int? offsetUs,
    double? value,
  }) {
    int? local;
    if (offsetUs != null) {
      final clamped = offsetUs.clamp(0, clip.durationUs);
      local = clip.kind == ClipKind.audio
          ? clamped
          : state.project.fps.snapToFrameUs(clamped).clamp(0, clip.durationUs);
    }
    return _withTrackEdit(clip, param, keyframeId,
        (t) => t.withMovedKey(keyframeId, offsetUs: local, value: value));
  }

  /// [clip] with new handles on keyframe [keyframeId] of [param]
  /// ([KeyframeTrack.withHandles]: preset segments convert exactly first,
  /// `aligned` keys keep both handles on one line, [breakAlignment] makes
  /// the key `free`). Pure; `null` when the key does not exist.
  TimelineClip? withKeyframeHandles(
    TimelineClip clip,
    TransformParam param,
    String keyframeId, {
    KeyframeTangent? inTangent,
    KeyframeTangent? outTangent,
    bool breakAlignment = false,
  }) {
    return _withTrackEdit(
      clip,
      param,
      keyframeId,
      (t) => t.withHandles(
        keyframeId,
        inTangent: inTangent,
        outTangent: outTangent,
        breakAlignment: breakAlignment,
      ),
    );
  }

  /// Moves a keyframe and/or changes its value as one undoable command.
  bool moveKeyframe(
    String clipId,
    TransformParam param,
    String keyframeId, {
    int? offsetUs,
    double? value,
  }) {
    final clip = _editableClip(clipId);
    if (clip == null) return false;
    final next = withKeyframeMoved(clip, param, keyframeId,
        offsetUs: offsetUs, value: value);
    if (next == null) return false;
    updateClip(next, description: 'Move keyframe');
    return true;
  }

  /// Sets keyframe handles as one undoable command
  /// (see [withKeyframeHandles]).
  bool setKeyframeHandles(
    String clipId,
    TransformParam param,
    String keyframeId, {
    KeyframeTangent? inTangent,
    KeyframeTangent? outTangent,
    bool breakAlignment = false,
  }) {
    final clip = _editableClip(clipId);
    if (clip == null) return false;
    final next = withKeyframeHandles(clip, param, keyframeId,
        inTangent: inTangent,
        outTangent: outTangent,
        breakAlignment: breakAlignment);
    if (next == null) return false;
    updateClip(next, description: 'Edit keyframe handles');
    return true;
  }

  /// Sets the tangent mode of a keyframe as one undoable command
  /// ([KeyframeTrack.withTangentMode]).
  bool setKeyframeTangentMode(
    String clipId,
    TransformParam param,
    String keyframeId,
    KeyframeTangentMode mode,
  ) {
    return _commitTrackEdit(clipId, param, keyframeId,
        (t) => t.withTangentMode(keyframeId, mode), 'Change tangent mode');
  }

  /// Clip state before the running keyframe gesture, if any.
  TimelineClip? _gestureBefore;
  int? _gestureSyncFrameId;

  bool get isKeyframeGestureActive => _gestureBefore != null;

  /// Starts a gesture (drag of a key or handle) on [clipId]: intermediate
  /// states go through [updateKeyframeGesture] without history, the end is
  /// one Undo step ([commitKeyframeGesture]) or a rollback
  /// ([cancelKeyframeGesture], e.g. Esc). A gesture still running is
  /// committed first. Returns false for a missing clip or a locked track.
  bool beginKeyframeGesture(String clipId) {
    if (_gestureBefore != null) commitKeyframeGesture();
    final clip = _editableClip(clipId);
    if (clip == null) return false;
    _gestureBefore = clip;
    _gestureSettled = state;
    return true;
  }

  ProjectState? _gestureSettled;

  /// [current] for panels that show nothing a keyframe or preview-surface drag
  /// changes: while a drag runs they get the state from before it, so they are
  /// not rebuilt on every step (too slow for a frame on a project with ~200 clips).
  ProjectState settledState(ProjectState current) {
    if (_gestureBefore != null) {
      final settled = _gestureSettled;
      if (settled != null && settled.project.id == current.project.id) {
        return settled;
      }
    }
    if (_previewDragBefore != null) {
      final settled = _previewSettled;
      if (settled != null && settled.project.id == current.project.id) {
        return settled;
      }
    }
    return current;
  }

  /// Shows [updated] (same clip as the gesture) without history. The
  /// engine is synced at most once per frame instead of on every call.
  void updateKeyframeGesture(TimelineClip updated) {
    final before = _gestureBefore;
    if (before == null || before.id != updated.id) return;
    _replaceClipInState(updated);
    if (_gestureSyncFrameId != null) return;
    final scheduler = SchedulerBinding.instance;
    _gestureSyncFrameId = scheduler.scheduleFrameCallback((_) {
      _gestureSyncFrameId = null;
      _syncEngine();
    });
    scheduler.ensureVisualUpdate();
  }

  /// Ends the gesture as one [UpdateClipCommand] (nothing when unchanged).
  bool commitKeyframeGesture({String? description}) {
    final before = _gestureBefore;
    if (before == null) return false;
    _gestureBefore = null;
    final hadPendingSync = _cancelGestureSync();
    final current = state.project.clipById(before.id);
    if (current == null || current == before) {
      if (hadPendingSync) _syncEngine();
      // Panels held back during the drag catch up.
      state = state.copyWith();
      _scheduleAutosave();
      return false;
    }
    commitClipUpdate(before, current,
        description: description ?? 'Edit keyframes');
    return true;
  }

  /// Rolls the gesture back without touching the history.
  void cancelKeyframeGesture() {
    final before = _gestureBefore;
    if (before == null) return;
    _gestureBefore = null;
    _cancelGestureSync();
    if (state.project.clipById(before.id) != before) {
      _replaceClipInState(before);
    }
    _syncEngine();
    _scheduleAutosave();
  }

  bool _cancelGestureSync() {
    final id = _gestureSyncFrameId;
    if (id == null) return false;
    _gestureSyncFrameId = null;
    SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    return true;
  }

  void _replaceClipInState(TimelineClip updated) {
    state = state.copyWith(
      project: state.project.copyWith(
        clips: state.project.clips
            .map((c) => c.id == updated.id ? updated : c)
            .toList(),
      ),
    );
  }

  /// Seeks the playhead to the previous keyframe before the current playhead on
  /// [clipId] (for [param] if specified, or across all active transform tracks).
  /// Returns the new clip-local offset in microseconds, or null if none exists.
  int? seekToPreviousKeyframe(String clipId, {TransformParam? param}) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return null;
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final currentLocalUs = playhead - clip.timelineStartUs;
    final toleranceUs = keyframeMatchToleranceUs;
    int? targetLocalUs;
    if (param != null) {
      targetLocalUs = clip.transform
          .trackFor(param)
          .previousKeyframeBefore(currentLocalUs, toleranceUs: toleranceUs)
          ?.offsetUs;
    } else {
      final all = clip.transform.allKeyframeOffsetsUs;
      targetLocalUs =
          all.where((o) => o < currentLocalUs - toleranceUs).lastOrNull;
    }
    if (targetLocalUs == null) return null;
    ref
        .read(playbackProvider.notifier)
        .seekUs(clip.timelineStartUs + targetLocalUs);
    return targetLocalUs;
  }

  /// Seeks the playhead to the next keyframe after the current playhead on
  /// [clipId] (for [param] if specified, or across all active transform tracks).
  /// Returns the new clip-local offset in microseconds, or null if none exists.
  int? seekToNextKeyframe(String clipId, {TransformParam? param}) {
    final clip = state.project.clipById(clipId);
    if (clip == null) return null;
    final playhead = ref.read(playbackProvider.notifier).playheadUs.value;
    final currentLocalUs = playhead - clip.timelineStartUs;
    final toleranceUs = keyframeMatchToleranceUs;
    int? targetLocalUs;
    if (param != null) {
      targetLocalUs = clip.transform
          .trackFor(param)
          .nextKeyframeAfter(currentLocalUs, toleranceUs: toleranceUs)
          ?.offsetUs;
    } else {
      final all = clip.transform.allKeyframeOffsetsUs;
      targetLocalUs =
          all.where((o) => o > currentLocalUs + toleranceUs).firstOrNull;
    }
    if (targetLocalUs == null) return null;
    ref
        .read(playbackProvider.notifier)
        .seekUs(clip.timelineStartUs + targetLocalUs);
    return targetLocalUs;
  }

  void applyEffectPreset(EffectPreset preset) {
    final selectedId = ref.read(playbackProvider).selectedClipId;
    if (selectedId == null) return;
    final clip = state.project.clipById(selectedId);
    if (clip == null || clip.kind == ClipKind.audio) return;
    final updated = clip.copyWith(effects: preset.apply(clip.effects));
    updateClip(updated, description: 'Apply ${preset.nameEn}');
  }

  void addTrack(TrackKind kind) {
    final sameKindCount =
        state.project.tracks.where((t) => t.kind == kind).length;
    final prefix = switch (kind) {
      TrackKind.video => 'Video',
      TrackKind.audio => 'Audio',
      TrackKind.text => 'Text',
    };
    final track = TimelineTrack(
      id: _newId(),
      name: '$prefix ${sameKindCount + 1}',
      kind: kind,
      order: state.project.tracks.length,
    );
    _executeCommand(AddTrackCommand(track));
  }

  void toggleTrackMute(String trackId) {
    final t = state.project.tracks.where((x) => x.id == trackId).firstOrNull;
    if (t == null) return;
    _executeCommand(
        UpdateTrackCommand(before: t, after: t.copyWith(muted: !t.muted)));
  }

  void toggleTrackHidden(String trackId) {
    final t = state.project.tracks.where((x) => x.id == trackId).firstOrNull;
    if (t == null) return;
    _executeCommand(
        UpdateTrackCommand(before: t, after: t.copyWith(hidden: !t.hidden)));
  }

  void toggleTrackLock(String trackId) {
    final t = state.project.tracks.where((x) => x.id == trackId).firstOrNull;
    if (t == null) return;
    _executeCommand(
        UpdateTrackCommand(before: t, after: t.copyWith(locked: !t.locked)));
  }

  void updateProjectSettings({
    required String name,
    required int width,
    required int height,
    required FrameRate fps,
  }) {
    _executeCommand(UpdateProjectSettingsCommand(
      oldName: state.project.name,
      oldWidth: state.project.width,
      oldHeight: state.project.height,
      oldFps: state.project.fps,
      newName: name,
      newWidth: width,
      newHeight: height,
      newFps: fps,
    ));
    syncPreviewSize();
  }

  Future<void> relinkAsset(String assetId, String newPath) async {
    if (!ref.mounted) return;
    final sessionToken = _projectSessionToken;
    final projectId = state.project.id;
    final asset = state.project.assetById(assetId);
    if (asset == null || !await File(newPath).exists()) return;
    if (!_isSessionValid(sessionToken, projectId)) return;
    final probed =
        await ref.read(engineControllerProvider).probeMediaAsync(newPath);
    if (!_isSessionValid(sessionToken, projectId)) return;
    _executeCommand(RelinkAssetCommand(
      assetId: assetId,
      oldPath: asset.filePath,
      newPath: newPath,
      newName: p.basename(newPath),
      newDurationUs: (probed != null && probed.valid) ? probed.durationUs : null,
    ));
  }

  void setMasterVolume(double volume, {required bool muted}) {
    if (!volume.isFinite) return;
    final project = state.project;
    final gain = volume.clamp(0.0, 1.0);
    final current = (project.masterVolume, project.masterMuted);
    if (current == (gain, muted)) {
      previewMasterVolume(gain, muted: muted);
      return;
    }
    _executeCommand(SetMasterVolumeCommand(before: current, after: (gain, muted)));
  }

  void previewMasterVolume(double volume, {required bool muted}) {
    if (!volume.isFinite) return;
    ref.read(engineControllerProvider)
        .setAudioGain(muted ? 0 : volume.clamp(0.0, 1.0));
  }

  void _syncHistoryEdit(VideoProject before, VideoProject after) {
    if ((before.masterVolume, before.masterMuted) !=
        (after.masterVolume, after.masterMuted) &&
        (before.width, before.height, before.fps, before.tracks, before.clips,
                before.assets) ==
            (after.width, after.height, after.fps, after.tracks, after.clips,
                after.assets)) {
      previewMasterVolume(after.masterVolume, muted: after.masterMuted);
      return;
    }
    _syncEngine();
  }

  void undo() {
    _cancelPreviewSync();
    _previewDragBefore = null;
    _previewSettled = null;
    _previewActive = false;
    _previewSentToEngine = false;
    final before = state.project;
    final prev = _history.undo(state.project);
    if (prev == null) return;
    _bumpRevision();
    state = state.copyWith(
      project: prev.copyWith(
        filePath: before.filePath,
        clearFilePath: before.filePath == null,
        updatedAtIso: before.updatedAtIso,
      ),
      canUndo: _history.canUndo,
      canRedo: _history.canRedo,
      isDirty: _hasUnsavedChanges,
    );
    _syncHistoryEdit(before, prev);
    _scheduleAutosave();
  }

  void redo() {
    _cancelPreviewSync();
    _previewDragBefore = null;
    _previewSettled = null;
    _previewActive = false;
    _previewSentToEngine = false;
    final before = state.project;
    final next = _history.redo(state.project);
    if (next == null) return;
    _bumpRevision();
    state = state.copyWith(
      project: next.copyWith(
        filePath: before.filePath,
        clearFilePath: before.filePath == null,
        updatedAtIso: before.updatedAtIso,
      ),
      canUndo: _history.canUndo,
      canRedo: _history.canRedo,
      isDirty: _hasUnsavedChanges,
    );
    _syncHistoryEdit(before, next);
    _scheduleAutosave();
  }

  /// Evaluates magnetic snapping using screen-pixel distance at the active
  /// [zoomPxPerSec], priority resolution (`playhead > marker > selectedClipEdge > clipEdge`),
  /// self-exclusion, optional trailing-edge snapping ([candidateDurationUs]),
  /// and anti-jitter hysteresis ([previousSnapLineUs]).
  SnapEvaluation evaluateSnap(
    int candidateUs, {
    int? candidateDurationUs,
    String? excludeClipId,
    Set<String> excludeClipIds = const {},
    double? zoomPxPerSec,
    double snapThresholdPx = 10.0,
    double priorityTieWindowPx = 2.5,
    int? snapRadiusUs,
    int? previousSnapLineUs,
  }) {
    final rawUs = candidateUs < 0 ? 0 : candidateUs;
    if (!ref.read(settingsProvider).snapEnabled) {
      return SnapEvaluation(snappedUs: rawUs);
    }

    final effectiveZoom =
        (zoomPxPerSec ?? ref.read(playbackProvider).zoomPxPerSec)
            .clamp(1.0, 2000.0);
    final radiusUs = snapRadiusUs ??
        ((snapThresholdPx / effectiveZoom) * 1000000.0).round();
    final tieWindowUs =
        ((priorityTieWindowPx / effectiveZoom) * 1000000.0).round();

    final excluded = <String>{
      ...excludeClipIds,
      ?excludeClipId,
    };
    final selectedIds = ref.read(playbackProvider).selectedClipIds;

    final targets = <({int timeUs, SnapTargetKind kind})>[
      (
        timeUs: ref.read(playbackProvider.notifier).playheadUs.value,
        kind: SnapTargetKind.playhead,
      ),
      for (final m in state.project.markers)
        (timeUs: m.positionUs, kind: SnapTargetKind.marker),
      (timeUs: 0, kind: SnapTargetKind.clipEdge),
      for (final c in state.project.clips)
        if (!excluded.contains(c.id)) ...[
          (
            timeUs: c.timelineStartUs,
            kind: selectedIds.contains(c.id)
                ? SnapTargetKind.selectedClipEdge
                : SnapTargetKind.clipEdge,
          ),
          (
            timeUs: c.timelineEndUs,
            kind: selectedIds.contains(c.id)
                ? SnapTargetKind.selectedClipEdge
                : SnapTargetKind.clipEdge,
          ),
        ],
    ];

    final edgeOffsets = <int>[
      0,
      if (candidateDurationUs != null && candidateDurationUs > 0)
        candidateDurationUs,
    ];

    int? bestTargetTimeUs;
    int bestEdgeOffsetUs = 0;
    int bestDistUs = radiusUs + 1;
    SnapTargetKind? bestKind;

    for (final offsetUs in edgeOffsets) {
      final edgeTimeUs = rawUs + offsetUs;
      for (final t in targets) {
        if (t.timeUs - offsetUs < 0) continue;
        final distUs = (t.timeUs - edgeTimeUs).abs();
        final isStickyPrev =
            previousSnapLineUs != null && t.timeUs == previousSnapLineUs;
        final allowedRadius =
            isStickyPrev ? (radiusUs * 1.25).round() : radiusUs;
        if (distUs > allowedRadius) continue;

        final effectiveDistUs =
            isStickyPrev ? max(0, distUs - (tieWindowUs ~/ 2)) : distUs;

        if (bestKind == null) {
          bestTargetTimeUs = t.timeUs;
          bestEdgeOffsetUs = offsetUs;
          bestDistUs = effectiveDistUs;
          bestKind = t.kind;
          continue;
        }

        final withinTie = (effectiveDistUs - bestDistUs).abs() <= tieWindowUs;
        final bool isBetter;
        if (withinTie && t.kind.priority != bestKind.priority) {
          isBetter = t.kind.priority < bestKind.priority;
        } else if (effectiveDistUs != bestDistUs) {
          isBetter = effectiveDistUs < bestDistUs;
        } else if (t.kind.priority != bestKind.priority) {
          isBetter = t.kind.priority < bestKind.priority;
        } else if (offsetUs != bestEdgeOffsetUs) {
          isBetter = offsetUs < bestEdgeOffsetUs;
        } else {
          isBetter = t.timeUs < (bestTargetTimeUs ?? t.timeUs);
        }

        if (isBetter) {
          bestTargetTimeUs = t.timeUs;
          bestEdgeOffsetUs = offsetUs;
          bestDistUs = effectiveDistUs;
          bestKind = t.kind;
        }
      }
    }

    if (bestTargetTimeUs != null && bestKind != null) {
      final snappedStart = max(0, bestTargetTimeUs - bestEdgeOffsetUs);
      return SnapEvaluation(
        snappedUs: snappedStart,
        snapLineUs: bestTargetTimeUs,
        targetKind: bestKind,
      );
    }

    return SnapEvaluation(
      snappedUs: state.project.fps.snapToFrameUs(rawUs),
    );
  }

  int snapCandidateUs(
    int candidateUs, {
    String? excludeClipId,
    Set<String> excludeClipIds = const {},
    int? candidateDurationUs,
    double? zoomPxPerSec,
    double snapThresholdPx = 10.0,
    int? snapRadiusUs,
    int? previousSnapLineUs,
  }) {
    return evaluateSnap(
      candidateUs,
      candidateDurationUs: candidateDurationUs,
      excludeClipId: excludeClipId,
      excludeClipIds: excludeClipIds,
      zoomPxPerSec: zoomPxPerSec,
      snapThresholdPx: snapThresholdPx,
      snapRadiusUs: snapRadiusUs,
      previousSnapLineUs: previousSnapLineUs,
    ).snappedUs;
  }

  void syncPreviewSize() {
    final quality = ref.read(settingsProvider).previewQuality;
    final pw = (state.project.width * quality.scale).round().clamp(160, 3840);
    final ph = (state.project.height * quality.scale).round().clamp(90, 2160);
    ref.read(engineControllerProvider).setPreviewResolution(pw, ph);
    _syncEngine();
  }

  void resyncEngine() {
    _syncEngine();
  }

  Future<void> generateProxyForAsset(String assetId) async {
    if (!ref.mounted) return;
    final sessionToken = _projectSessionToken;
    final projectId = state.project.id;
    final asset = state.project.assetById(assetId);
    if (asset == null ||
        asset.type != MediaAssetType.video ||
        asset.isMissing ||
        state.generatingProxyIds.contains(assetId)) {
      return;
    }
    if (asset.proxyPath != null && await File(asset.proxyPath!).exists()) {
      return;
    }
    if (!_isSessionValid(sessionToken, projectId)) return;

    state = state.copyWith(
      generatingProxyIds: {...state.generatingProxyIds, assetId},
    );

    final outProxy = ref.read(sqliteCacheProvider).proxyPathFor(assetId);
    var ok = false;
    try {
      ok = await ref
          .read(engineControllerProvider)
          .generateProxyAsync(asset.filePath, outProxy, maxHeight: 480);
    } catch (e, st) {
      debugPrint('Proxy generation failed for $assetId: $e\n$st');
    }

    if (!ref.mounted) return;
    final nextIds = Set<String>.from(state.generatingProxyIds)..remove(assetId);
    if (!_isSessionValid(sessionToken, projectId)) {
      state = state.copyWith(generatingProxyIds: nextIds);
      return;
    }
    if (ok && state.project.assets.any((a) => a.id == assetId)) {
      final nextAssets = state.project.assets
          .map((a) => a.id == assetId ? a.copyWith(proxyPath: outProxy) : a)
          .toList();
      // Proxy files are derived caches; do not bump user document revision.
      state = state.copyWith(
        project: state.project.copyWith(assets: nextAssets),
        generatingProxyIds: nextIds,
        isDirty: _hasUnsavedChanges,
      );
      _syncEngine();
    } else {
      state = state.copyWith(generatingProxyIds: nextIds);
    }
  }

  Future<void> generateMissingProxies() async {
    if (!ref.mounted) return;
    final sessionToken = _projectSessionToken;
    final projectId = state.project.id;
    final snapshot = List<MediaAsset>.from(state.project.assets);
    for (final a in snapshot) {
      if (!_isSessionValid(sessionToken, projectId)) return;
      if (a.type == MediaAssetType.video && !a.isMissing) {
        final hasProxy =
            a.proxyPath != null && File(a.proxyPath!).existsSync();
        if (!hasProxy) {
          await generateProxyForAsset(a.id);
        }
      }
    }
  }

  void _executeCommand(EditorCommand cmd) {
    _cancelPreviewSync();
    _previewDragBefore = null;
    _previewSettled = null;
    _previewActive = false;
    _previewSentToEngine = false;
    final before = state.project;
    final next = _history.perform(before, cmd);
    _bumpRevision();
    state = state.copyWith(
      project: next,
      canUndo: _history.canUndo,
      canRedo: _history.canRedo,
      isDirty: _hasUnsavedChanges,
    );
    _syncHistoryEdit(before, next);
    _scheduleAutosave();
  }

  /// Number of full timeline JSON syncs requested from the engine (tests and
  /// performance checks: a gesture must sync at most once a frame).
  @visibleForTesting
  int debugEngineSyncCount = 0;

  /// Number of lightweight single-clip transform previews sent to the engine.
  @visibleForTesting
  int debugEngineTransformPreviewCount = 0;

  void _syncEngine() {
    if (!ref.mounted) return;
    debugEngineSyncCount++;
    final engine = ref.read(engineControllerProvider);
    if (!engine.isNativeReady) return;
    final settings = ref.read(settingsProvider);
    engine.setAudioGain(settings.monitorMuted ? 0 : settings.monitorVolume,
        monitor: true);
    engine.syncTimelineJson(
      state.project.toEngineTimelineJson(useProxies: settings.useProxyPlayback),
    );
  }

  void _cancelAutosaveTimers() {
    _autosaveTimer?.cancel();
    _autosaveDeadline?.cancel();
    _autosaveTimer = null;
    _autosaveDeadline = null;
    _autosaveRetrying = false;
  }

  bool get _isAutosaveImmediate =>
      ref.read(settingsProvider).autosaveSeconds ==
      SettingsState.autosaveImmediately;

  bool get _isGestureActive => _previewActive || _gestureBefore != null;

  bool get _needsAutosave => _hasUnsavedChanges &&
      (state.project.filePath != null || _recoveryRevision != _revision);

  void _scheduleAutosave({bool afterFailure = false}) {
    final settings = ref.read(settingsProvider);
    if (!settings.autosaveEnabled || !_needsAutosave || _shutdown != null ||
        _autosaveQueued) {
      return;
    }
    final token = _projectSessionToken;
    final id = state.project.id;
    final interval = Duration(seconds: settings.autosaveSeconds);
    void start() {
      _cancelAutosaveTimers();
      if (!_isSessionValid(token, id)) return;
      _autosaveQueued = true;
      unawaited(_runAutosave(token, id));
    }

    if (_isAutosaveImmediate) {
      // The end of the gesture schedules the write.
      if (_isGestureActive) return;
      // Already due within this frame. Not restarted, so a stream of changes
      // cannot postpone the write for ever.
      if (_autosaveTimer != null && !_autosaveRetrying && !afterFailure) {
        return;
      }
      _cancelAutosaveTimers();
      _autosaveRetrying = afterFailure;
      _autosaveTimer = Timer(
        afterFailure ? _immediateRetryDelay : _immediateDelay,
        start,
      );
      return;
    }

    _autosaveTimer?.cancel();
    _autosaveTimer = Timer(interval, start);
    _autosaveDeadline ??= Timer(interval * 2, start);
    if (state.autosaveStatus != AutosaveStatus.waiting &&
        state.autosaveStatus != AutosaveStatus.failed) {
      state = state.copyWith(autosaveStatus: AutosaveStatus.waiting);
    }
  }

  Future<void> _runAutosave(int token, String id) async {
    await _queueWrite(() async {
      if (!_isSessionValid(token, id) || !_needsAutosave ||
          !ref.read(settingsProvider).autosaveEnabled || _shutdown != null ||
          (_isAutosaveImmediate && _isGestureActive)) {
        return;
      }
      final path = state.project.filePath;
      state = state.copyWith(autosaveStatus: AutosaveStatus.writing);
      if (path != null) {
        if (await _performSave(token, id, targetPath: path, automatic: true)) {
          return;
        }
        if (_isSessionValid(token, id)) await _writeRecovery(token, id);
        return;
      }
      final written = await _writeRecovery(token, id);
      if (!_isSessionValid(token, id)) return;
      state = written
          ? state.copyWith(autosaveStatus: AutosaveStatus.draft,
              lastAutosaveAt: DateTime.now())
          : state.copyWith(autosaveStatus: AutosaveStatus.failed);
    });
    if (!_isSessionValid(token, id)) return;
    _autosaveQueued = false;
    _scheduleAutosave(
      afterFailure: state.autosaveStatus == AutosaveStatus.failed,
    );
  }

  Future<bool> _writeRecovery(int token, String id) async {
    if (!_isSessionValid(token, id)) return false;
    final revision = _revision;
    if (_recoveryRevision == revision) return true;
    try {
      await ref.read(projectRepositoryProvider).writeAutosave(state.project);
      if (!_isSessionValid(token, id)) return false;
      _recoveryRevision = revision;
      return true;
    } catch (error) {
      debugPrint('Could not write project recovery: $error');
      return false;
    }
  }

  int _applySnap(int rawUs) =>
      state.project.fps.snapToFrameUs(rawUs < 0 ? 0 : rawUs);

  TimelineTrack? _resolveTrackForMedia(
    MediaAssetType type, {
    String? preferredTrackId,
  }) {
    final neededKind =
        type == MediaAssetType.audio ? TrackKind.audio : TrackKind.video;
    if (preferredTrackId != null) {
      final preferred = state.project.tracks
          .where((t) => t.id == preferredTrackId)
          .firstOrNull;
      if (preferred != null &&
          !preferred.locked &&
          preferred.kind == neededKind) {
        return preferred;
      }
    }
    return state.project.tracks
        .where((t) => t.kind == neededKind && !t.locked)
        .firstOrNull;
  }

  bool _isClipCompatibleWithTrack(ClipKind clipKind, TrackKind trackKind) {
    if (clipKind == ClipKind.audio) return trackKind == TrackKind.audio;
    if (clipKind == ClipKind.text) {
      return trackKind == TrackKind.text || trackKind == TrackKind.video;
    }
    return trackKind == TrackKind.video;
  }

  int _nextAvailableEndOnTrack(String trackId) {
    var end = 0;
    for (final c in state.project.clips) {
      if (c.trackId == trackId && c.timelineEndUs > end) {
        end = c.timelineEndUs;
      }
    }
    return end;
  }
}

final projectProvider =
    NotifierProvider<ProjectNotifier, ProjectState>(ProjectNotifier.new);
