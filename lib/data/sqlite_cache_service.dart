import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import '../core/time/rational_time.dart';
import '../integrations/publish_models.dart';
import '../integrations/publish_queue_models.dart';
import '../integrations/verified_publish_media.dart';

@immutable
class ProjectFolderEntry {
  const ProjectFolderEntry({
    required this.id,
    required this.name,
    required this.createdAtIso,
    required this.updatedAtIso,
  });

  final String id;
  final String name;
  final String createdAtIso;
  final String updatedAtIso;

  ProjectFolderEntry copyWith({
    String? id,
    String? name,
    String? createdAtIso,
    String? updatedAtIso,
  }) {
    return ProjectFolderEntry(
      id: id ?? this.id,
      name: name ?? this.name,
      createdAtIso: createdAtIso ?? this.createdAtIso,
      updatedAtIso: updatedAtIso ?? this.updatedAtIso,
    );
  }
}

@immutable
class RecentProjectEntry {
  const RecentProjectEntry({
    required this.id,
    required this.name,
    required this.filePath,
    required this.updatedAtIso,
    this.createdAtIso,
    this.width = 1920,
    this.height = 1080,
    this.fpsNum = 30,
    this.fpsDen = 1,
    this.thumbnailPath,
    this.folderId,
    this.isMissing = false,
  });

  final String id;
  final String name;
  final String filePath;
  final String updatedAtIso;
  final String? createdAtIso;
  final int width;
  final int height;
  final int fpsNum;
  final int fpsDen;
  final String? thumbnailPath;
  final String? folderId;
  final bool isMissing;

  FrameRate get fps =>
      FrameRate(fpsNum > 0 ? fpsNum : 30, fpsDen > 0 ? fpsDen : 1);

  String get resolutionLabel =>
      (width > 0 && height > 0) ? '$width×$height' : '1920×1080';

  DateTime get updatedAt =>
      DateTime.tryParse(updatedAtIso) ?? DateTime.fromMillisecondsSinceEpoch(0);

  DateTime get createdAt =>
      DateTime.tryParse(createdAtIso ?? updatedAtIso) ?? updatedAt;

  RecentProjectEntry copyWith({
    String? id,
    String? name,
    String? filePath,
    String? updatedAtIso,
    String? createdAtIso,
    int? width,
    int? height,
    int? fpsNum,
    int? fpsDen,
    String? thumbnailPath,
    String? folderId,
    bool clearFolderId = false,
    bool? isMissing,
  }) {
    return RecentProjectEntry(
      id: id ?? this.id,
      name: name ?? this.name,
      filePath: filePath ?? this.filePath,
      updatedAtIso: updatedAtIso ?? this.updatedAtIso,
      createdAtIso: createdAtIso ?? this.createdAtIso,
      width: width ?? this.width,
      height: height ?? this.height,
      fpsNum: fpsNum ?? this.fpsNum,
      fpsDen: fpsDen ?? this.fpsDen,
      thumbnailPath: thumbnailPath ?? this.thumbnailPath,
      folderId: clearFolderId ? null : (folderId ?? this.folderId),
      isMissing: isMissing ?? this.isMissing,
    );
  }
}

class SqliteCacheService {
  /// `PRAGMA user_version` of the database. 1 is the Publish Studio schema
  /// created before versioning, 2 adds the persistent publish queue.
  static const publishSchemaVersion = 2;

  Database? _db;
  String? _cacheRootPath;
  bool _publishQueueReadOnly = false;

  String? get cacheRootPath => _cacheRootPath;
  bool get isInitialized => _db != null;

  /// True when the database was written by a newer build. The queue is then
  /// shown but never changed, so a downgrade cannot corrupt newer jobs.
  bool get publishQueueReadOnly => _publishQueueReadOnly;

  String get projectsDirectoryPath {
    final base = _cacheRootPath ?? Directory.systemTemp.path;
    final dir = Directory(p.join(base, 'projects'));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir.path;
  }

  Future<void> init({String? overrideDirectory}) async {
    if (_db != null) return;
    final dirPath =
        overrideDirectory ?? (await getApplicationSupportDirectory()).path;
    final root = Directory(p.join(dirPath, 'vexumi_data'));
    if (!root.existsSync()) {
      root.createSync(recursive: true);
    }
    _cacheRootPath = root.path;
    final thumbs = Directory(p.join(root.path, 'thumbnails'));
    if (!thumbs.existsSync()) thumbs.createSync(recursive: true);
    final proxies = Directory(p.join(root.path, 'proxies'));
    if (!proxies.existsSync()) proxies.createSync(recursive: true);
    final projectsDir = Directory(p.join(root.path, 'projects'));
    if (!projectsDir.existsSync()) projectsDir.createSync(recursive: true);

    final dbPath = p.join(root.path, 'vexumi_cache.db');
    _db = sqlite3.open(dbPath);
    // A second running editor may hold a short write lock on the same file.
    _db!.execute('PRAGMA busy_timeout = 5000;');
    _db!.execute('''
      CREATE TABLE IF NOT EXISTS recent_projects (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        file_path TEXT NOT NULL UNIQUE,
        updated_at TEXT NOT NULL
      );
    ''');
    _migrateRecentProjectsTable(_db!);
    _db!.execute('''
      CREATE TABLE IF NOT EXISTS project_folders (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''');
    _db!.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');
    _db!.execute('''
      CREATE TABLE IF NOT EXISTS media_cache (
        file_path TEXT PRIMARY KEY,
        duration_us INTEGER NOT NULL,
        width INTEGER NOT NULL,
        height INTEGER NOT NULL,
        thumbnail_path TEXT,
        updated_at TEXT NOT NULL
      );
    ''');
    _db!.execute('''
      CREATE TABLE IF NOT EXISTS ai_analysis_cache (
        file_path TEXT PRIMARY KEY,
        transcript_json TEXT NOT NULL,
        highlights_json TEXT NOT NULL,
        scenes_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''');
    _db!.execute('''
      CREATE TABLE IF NOT EXISTS publish_drafts (
        id TEXT PRIMARY KEY,
        updated_at TEXT NOT NULL,
        document TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS publish_drafts_updated ON publish_drafts(updated_at DESC);
      CREATE TABLE IF NOT EXISTS publish_attempts (
        id TEXT PRIMARY KEY,
        draft_id TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        document TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS publish_attempts_draft ON publish_attempts(draft_id, updated_at DESC);
      CREATE TABLE IF NOT EXISTS publish_templates (
        id TEXT PRIMARY KEY,
        updated_at TEXT NOT NULL,
        document TEXT NOT NULL
      );
    ''');
    _migratePublishSchema(_db!);
  }

  void _migratePublishSchema(Database db) {
    final version = db.select('PRAGMA user_version;').first['user_version'] as int;
    if (version > publishSchemaVersion) {
      _publishQueueReadOnly = true;
      return;
    }
    if (version == publishSchemaVersion) return;
    db.execute('BEGIN IMMEDIATE;');
    try {
      // Version 0 -> 1: the publish tables created above are the v1 schema.
      // Version 1 -> 2: persistent publish queue. Times used for ordering and
      // leases are integer UTC microseconds so comparisons stay exact.
      db.execute('''
        CREATE TABLE IF NOT EXISTS publish_jobs (
          id TEXT PRIMARY KEY,
          draft_id TEXT NOT NULL,
          attempt_id TEXT NOT NULL UNIQUE,
          destination TEXT NOT NULL,
          account_id TEXT NOT NULL,
          mode TEXT NOT NULL,
          dedupe_key TEXT NOT NULL,
          state TEXT NOT NULL,
          run_at_us INTEGER NOT NULL,
          revision INTEGER NOT NULL,
          lease_owner TEXT,
          lease_until_us INTEGER,
          updated_at TEXT NOT NULL,
          document TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS publish_jobs_due ON publish_jobs(state, run_at_us);
        CREATE INDEX IF NOT EXISTS publish_jobs_draft ON publish_jobs(draft_id);
        CREATE UNIQUE INDEX IF NOT EXISTS publish_jobs_dedupe ON publish_jobs(dedupe_key)
          WHERE state NOT IN ('failed', 'cancelled', 'skipped');
        CREATE TABLE IF NOT EXISTS publish_job_events (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          job_id TEXT NOT NULL,
          at TEXT NOT NULL,
          document TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS publish_job_events_job ON publish_job_events(job_id, id);
      ''');
      db.execute('PRAGMA user_version = $publishSchemaVersion;');
      db.execute('COMMIT;');
    } catch (_) {
      db.execute('ROLLBACK;');
      rethrow;
    }
  }

  /// Inserts ([expectedRevision] 0) or updates a job only if it still has
  /// [expectedRevision]. The job row and its history event are one transaction.
  PublishJob savePublishJob(
    PublishJob job, {
    required int expectedRevision,
    PublishJobEvent? event,
  }) {
    if (_publishQueueReadOnly) throw const PublishQueueReadOnly();
    final db = _publishDatabase;
    final next = job.copyWith(revision: expectedRevision + 1);
    final values = [
      next.draftId,
      next.attemptId,
      next.destination.name,
      next.accountId,
      next.mode.name,
      next.dedupeKey,
      next.state.name,
      next.runAtUtc.microsecondsSinceEpoch,
      next.revision,
      next.updatedAt.toUtc().toIso8601String(),
      jsonEncode(next.toJson()),
    ];
    db.execute('BEGIN IMMEDIATE;');
    try {
      if (expectedRevision == 0) {
        db.execute('''
          INSERT INTO publish_jobs (id, draft_id, attempt_id, destination,
            account_id, mode, dedupe_key, state, run_at_us, revision,
            updated_at, document)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''', [next.id, ...values]);
      } else {
        db.execute('''
          UPDATE publish_jobs SET draft_id = ?, attempt_id = ?, destination = ?,
            account_id = ?, mode = ?, dedupe_key = ?, state = ?, run_at_us = ?,
            revision = ?, updated_at = ?, document = ?
          WHERE id = ? AND revision = ?
        ''', [...values, next.id, expectedRevision]);
        if (db.updatedRows != 1) throw PublishJobConflict(job.id);
      }
      if (event != null) {
        db.execute(
          'INSERT INTO publish_job_events (job_id, at, document) VALUES (?, ?, ?)',
          [
            event.jobId,
            event.at.toUtc().toIso8601String(),
            jsonEncode(event.toJson()),
          ],
        );
      }
      db.execute('COMMIT;');
      return next;
    } catch (failure) {
      db.execute('ROLLBACK;');
      if (failure is SqliteException) {
        // SQLite reports whichever constraint it checks first, so an insert
        // of a stored id is identified by the id itself.
        if (expectedRevision == 0 && getPublishJob(job.id) != null) {
          throw PublishJobConflict(job.id);
        }
        if (failure.message.contains('publish_jobs.dedupe_key')) {
          throw PublishJobDuplicate(next.dedupeKey);
        }
      }
      rethrow;
    }
  }

  List<PublishJob> getPublishJobs() => _publishDatabase
      .select(
        'SELECT document, revision FROM publish_jobs ORDER BY run_at_us, id',
      )
      .map(_publishJob)
      .toList();

  PublishJob? getPublishJob(String id) => _publishDatabase
      .select('SELECT document, revision FROM publish_jobs WHERE id = ?', [id])
      .map(_publishJob)
      .firstOrNull;

  List<PublishJobEvent> getPublishJobEvents(String jobId) => _publishDatabase
      .select(
        'SELECT document FROM publish_job_events WHERE job_id = ? ORDER BY id',
        [jobId],
      )
      .map(
        (row) => PublishJobEvent.fromJson(
          jsonDecode(row['document'] as String) as PublishJson,
        ),
      )
      .toList();

  /// Jobs that are not finished still depend on their draft.
  bool hasActivePublishJobs(String draftId) => _publishDatabase.select(
    '''
    SELECT 1 FROM publish_jobs WHERE draft_id = ? AND state NOT IN
      ('published', 'deliveredToInbox', 'manuallyCompleted', 'failed',
       'cancelled', 'skipped')
    LIMIT 1
  ''',
    [draftId],
  ).isNotEmpty;

  /// Claims the job for [owner] until [untilUtc] unless another owner holds an
  /// unexpired lease. Returns false when the claim was refused.
  bool tryLeasePublishJob(
    String id,
    String owner, {
    required DateTime nowUtc,
    required DateTime untilUtc,
  }) {
    if (_publishQueueReadOnly) return false;
    final db = _publishDatabase;
    db.execute(
      '''
      UPDATE publish_jobs SET lease_owner = ?, lease_until_us = ?
      WHERE id = ? AND (lease_owner IS NULL OR lease_owner = ?
        OR lease_until_us IS NULL OR lease_until_us <= ?)
    ''',
      [
        owner,
        untilUtc.microsecondsSinceEpoch,
        id,
        owner,
        nowUtc.microsecondsSinceEpoch,
      ],
    );
    return db.updatedRows == 1;
  }

  void releasePublishJobLease(String id, String owner) => _publishDatabase.execute(
    'UPDATE publish_jobs SET lease_owner = NULL, lease_until_us = NULL '
    'WHERE id = ? AND lease_owner = ?',
    [id, owner],
  );

  ({String? owner, DateTime? untilUtc}) publishJobLease(String id) {
    final row = _publishDatabase.select(
      'SELECT lease_owner, lease_until_us FROM publish_jobs WHERE id = ?',
      [id],
    ).firstOrNull;
    final until = row?['lease_until_us'] as int?;
    return (
      owner: row?['lease_owner'] as String?,
      untilUtc: until == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(until, isUtc: true),
    );
  }

  PublishJob _publishJob(Row row) => PublishJob.fromJson(
    jsonDecode(row['document'] as String) as PublishJson,
    revision: row['revision'] as int,
  );

  PublishAttempt? getPublishAttempt(String id) => _publishDatabase
      .select('SELECT document FROM publish_attempts WHERE id = ?', [id])
      .map(
        (row) => PublishAttempt.fromJson(
          jsonDecode(row['document'] as String) as PublishJson,
        ),
      )
      .firstOrNull;

  void savePublishAttempt(PublishAttempt attempt) {
    _publishDatabase.execute('''
      INSERT INTO publish_attempts (id, draft_id, updated_at, document) VALUES (?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET updated_at = excluded.updated_at, document = excluded.document
    ''', [
      attempt.id, attempt.draftId,
      (attempt.updatedAt ?? attempt.startedAt).toUtc().toIso8601String(),
      jsonEncode(attempt.toJson()),
    ]);
  }

  List<PublishAttempt> getPublishAttempts(String draftId) => _publishDatabase.select(
    'SELECT document FROM publish_attempts WHERE draft_id = ? ORDER BY updated_at DESC, id',
    [draftId],
  ).map((row) => PublishAttempt.fromJson(jsonDecode(row['document'] as String) as PublishJson)).toList();

  bool hasInstagramDeliveryConflict(String attemptId, String accountId, String sha256) {
    final rows = _publishDatabase.select(r'''
      SELECT id, document FROM publish_attempts
      WHERE id = ? OR (
        json_extract(document, '$.destination') = 'instagramReels'
        AND json_extract(document, '$.accountId') = ?
        AND json_extract(document, '$.fingerprint.sha256') = ?
      )
    ''', [attemptId, accountId, sha256]);
    return rows.any((row) => row['id'] == attemptId ||
        PublishAttempt.fromJson(jsonDecode(row['document'] as String) as PublishJson)
            .blocksNewDelivery);
  }

  List<PublishDraft> getPublishDrafts() =>
      _publishRows('publish_drafts').map(PublishDraft.fromJson).toList();

  List<MetadataTemplate> getPublishTemplates() =>
      _publishRows('publish_templates').map(MetadataTemplate.fromJson).toList();

  void savePublishDraft(PublishDraft draft) => _savePublishRow(
    'publish_drafts',
    draft.id,
    draft.updatedAt,
    draft.toJson(),
  );

  void savePublishTemplate(MetadataTemplate template) => _savePublishRow(
    'publish_templates',
    template.id,
    template.updatedAt,
    template.toJson(),
  );

  void deletePublishDraft(String id) =>
      _publishDatabase.execute('DELETE FROM publish_drafts WHERE id = ?', [id]);

  void deletePublishTemplate(String id) => _publishDatabase.execute(
    'DELETE FROM publish_templates WHERE id = ?',
    [id],
  );

  Database get _publishDatabase =>
      _db ?? (throw StateError('SQLite cache is not initialized'));

  Iterable<PublishJson> _publishRows(String table) => _publishDatabase
      .select('SELECT document FROM $table ORDER BY updated_at DESC, id')
      .map((row) => jsonDecode(row['document'] as String) as PublishJson);

  void _savePublishRow(
    String table,
    String id,
    DateTime date,
    PublishJson document,
  ) {
    _publishDatabase.execute(
      '''
      INSERT INTO $table (id, updated_at, document) VALUES (?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET updated_at = excluded.updated_at, document = excluded.document
    ''',
      [id, date.toUtc().toIso8601String(), jsonEncode(document)],
    );
  }

  void _migrateRecentProjectsTable(Database db) {
    final cols = db
        .select('PRAGMA table_info(recent_projects);')
        .map((r) => r['name'] as String)
        .toSet();
    if (!cols.contains('created_at')) {
      db.execute('ALTER TABLE recent_projects ADD COLUMN created_at TEXT;');
    }
    if (!cols.contains('width')) {
      db.execute(
          'ALTER TABLE recent_projects ADD COLUMN width INTEGER NOT NULL DEFAULT 1920;');
    }
    if (!cols.contains('height')) {
      db.execute(
          'ALTER TABLE recent_projects ADD COLUMN height INTEGER NOT NULL DEFAULT 1080;');
    }
    if (!cols.contains('fps_num')) {
      db.execute(
          'ALTER TABLE recent_projects ADD COLUMN fps_num INTEGER NOT NULL DEFAULT 30;');
    }
    if (!cols.contains('fps_den')) {
      db.execute(
          'ALTER TABLE recent_projects ADD COLUMN fps_den INTEGER NOT NULL DEFAULT 1;');
    }
    if (!cols.contains('thumbnail_path')) {
      db.execute('ALTER TABLE recent_projects ADD COLUMN thumbnail_path TEXT;');
    }
    if (!cols.contains('folder_id')) {
      db.execute('ALTER TABLE recent_projects ADD COLUMN folder_id TEXT;');
    }
  }

  String thumbnailPathFor(String assetId) {
    final base = _cacheRootPath ?? Directory.systemTemp.path;
    return p.join(base, 'thumbnails', '$assetId.png');
  }

  String proxyPathFor(String assetId) {
    final base = _cacheRootPath ?? Directory.systemTemp.path;
    return p.join(base, 'proxies', '${assetId}_proxy.mp4');
  }

  String autosavePath() {
    final base = _cacheRootPath ?? Directory.systemTemp.path;
    return p.join(base, 'autosave.vxproj');
  }

  String crashLockPath() {
    final base = _cacheRootPath ?? Directory.systemTemp.path;
    return p.join(base, 'session.lock');
  }

  String defaultProjectFilePath(String projectId) {
    return p.join(projectsDirectoryPath, '$projectId.vxproj');
  }

  void recordRecentProject({
    required String id,
    required String name,
    required String filePath,
    String? createdAtIso,
    String? updatedAtIso,
    int width = 1920,
    int height = 1080,
    int fpsNum = 30,
    int fpsDen = 1,
    String? thumbnailPath,
    String? folderId,
  }) {
    final db = _db;
    if (db == null) return;
    final nowIso = DateTime.now().toIso8601String();
    final updatedIso = updatedAtIso ?? nowIso;
    final createdIso = createdAtIso ?? updatedIso;

    db.execute('BEGIN IMMEDIATE;');
    try {
      // If another project previously owned this file_path (e.g. Save As
      // overwriting an existing .vxproj), remove that superseded registry row
      // so the UNIQUE(file_path) constraint cannot conflict.
      db.execute(
        'DELETE FROM recent_projects WHERE file_path = ? AND id != ?;',
        [filePath, id],
      );

      final existingById = db.select(
        'SELECT id FROM recent_projects WHERE id = ? LIMIT 1;',
        [id],
      );

      if (existingById.isNotEmpty) {
        // Update in-place to preserve created_at, folder_id, and existing
        // thumbnail_path metadata without deleting/recreating the row.
        db.execute(
          '''
          UPDATE recent_projects
          SET
            name = ?,
            file_path = ?,
            updated_at = ?,
            created_at = COALESCE(created_at, ?),
            width = ?,
            height = ?,
            fps_num = ?,
            fps_den = ?,
            thumbnail_path = COALESCE(?, thumbnail_path),
            folder_id = COALESCE(?, folder_id)
          WHERE id = ?;
          ''',
          [
            name,
            filePath,
            updatedIso,
            createdIso,
            width,
            height,
            fpsNum,
            fpsDen,
            thumbnailPath,
            folderId,
            id,
          ],
        );
      } else {
        db.execute(
          '''
          INSERT INTO recent_projects (
            id, name, file_path, updated_at, created_at, width, height, fps_num, fps_den, thumbnail_path, folder_id
          )
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
          ''',
          [
            id,
            name,
            filePath,
            updatedIso,
            createdIso,
            width,
            height,
            fpsNum,
            fpsDen,
            thumbnailPath,
            folderId,
          ],
        );
      }
      db.execute('COMMIT;');
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  void removeRecentProjectByPath(String filePath) {
    _db?.execute(
      'DELETE FROM recent_projects WHERE file_path = ?;',
      [filePath],
    );
  }

  void removeRecentProjectById(String id) {
    _db?.execute(
      'DELETE FROM recent_projects WHERE id = ?;',
      [id],
    );
  }

  void updateRecentProjectName(String filePath, String newName) {
    _db?.execute(
      'UPDATE recent_projects SET name = ?, updated_at = ? WHERE file_path = ?;',
      [newName, DateTime.now().toIso8601String(), filePath],
    );
  }

  List<ProjectFolderEntry> getProjectFolders() {
    final db = _db;
    if (db == null) return const [];
    final rows = db.select('''
      SELECT id, name, created_at, updated_at
      FROM project_folders
      ORDER BY created_at ASC;
    ''');
    return rows
        .map(
          (r) => ProjectFolderEntry(
            id: r['id'] as String,
            name: r['name'] as String,
            createdAtIso: r['created_at'] as String,
            updatedAtIso: r['updated_at'] as String,
          ),
        )
        .toList();
  }

  ProjectFolderEntry createProjectFolder({
    required String id,
    required String name,
  }) {
    final nowIso = DateTime.now().toIso8601String();
    _db?.execute(
      '''
      INSERT INTO project_folders (id, name, created_at, updated_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        updated_at = excluded.updated_at;
      ''',
      [id, name.trim(), nowIso, nowIso],
    );
    return ProjectFolderEntry(
      id: id,
      name: name.trim(),
      createdAtIso: nowIso,
      updatedAtIso: nowIso,
    );
  }

  void renameProjectFolder(String folderId, String newName) {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    _db?.execute(
      '''
      UPDATE project_folders
      SET name = ?, updated_at = ?
      WHERE id = ?;
      ''',
      [trimmed, DateTime.now().toIso8601String(), folderId],
    );
  }

  /// Deletes a folder and safely returns all projects belonging to it back to
  /// the general list (`folder_id = NULL`). Never deletes any projects.
  void deleteProjectFolder(String folderId) {
    final db = _db;
    if (db == null) return;
    db.execute(
      'UPDATE recent_projects SET folder_id = NULL WHERE folder_id = ?;',
      [folderId],
    );
    db.execute(
      'DELETE FROM project_folders WHERE id = ?;',
      [folderId],
    );
  }

  void moveProjectToFolder(String projectId, String? folderId) {
    _db?.execute(
      'UPDATE recent_projects SET folder_id = ? WHERE id = ?;',
      [folderId, projectId],
    );
  }

  /// Discovers any `.vxproj` files in [projectsDirectoryPath] that were created
  /// previously and ensures their metadata is registered in `recent_projects`.
  void discoverExistingProjects() {
    final db = _db;
    if (db == null) return;
    try {
      final projDir = Directory(projectsDirectoryPath);
      if (projDir.existsSync()) {
        for (final entity in projDir.listSync()) {
          if (entity is File &&
              entity.path.toLowerCase().endsWith('.vxproj')) {
            _tryInspectAndRegisterFile(entity);
          }
        }
      }
    } catch (_) {
      // Ignore file system errors during background discovery
    }
  }

  void _tryInspectAndRegisterFile(File file) {
    try {
      final raw = file.readAsStringSync();
      final map = jsonDecode(raw);
      if (map is! Map<String, dynamic>) return;
      final id =
          (map['id'] as String?) ?? p.basenameWithoutExtension(file.path);
      final name =
          (map['name'] as String?) ?? p.basenameWithoutExtension(file.path);
      final width = (map['width'] as int?) ?? 1920;
      final height = (map['height'] as int?) ?? 1080;
      var fpsNum = 30;
      var fpsDen = 1;
      if (map['fps'] is Map<String, dynamic>) {
        final fpsMap = map['fps'] as Map<String, dynamic>;
        fpsNum = (fpsMap['num'] as int?) ?? 30;
        fpsDen = (fpsMap['den'] as int?) ?? 1;
      }
      final stat = file.statSync();
      final updatedAtIso =
          (map['updatedAtIso'] as String?) ?? stat.modified.toIso8601String();
      final createdAtIso =
          (map['createdAtIso'] as String?) ?? stat.changed.toIso8601String();

      String? thumbPath;
      final assets = map['assets'];
      if (assets is List) {
        for (final item in assets) {
          if (item is Map<String, dynamic>) {
            final tPath = item['thumbnailPath'] as String?;
            if (tPath != null && tPath.isNotEmpty && File(tPath).existsSync()) {
              thumbPath = tPath;
              break;
            }
            final fPath = item['filePath'] as String?;
            final type = item['type'] as String?;
            if (type == 'image' &&
                fPath != null &&
                fPath.isNotEmpty &&
                File(fPath).existsSync()) {
              thumbPath = fPath;
              break;
            }
          }
        }
      }

      final db = _db;
      if (db != null) {
        final existing = db.select(
          'SELECT file_path FROM recent_projects WHERE id = ? LIMIT 1;',
          [id],
        );
        if (existing.isNotEmpty) {
          final registeredPath = existing.first['file_path'] as String;
          if (registeredPath != file.path && File(registeredPath).existsSync()) {
            // Project was saved elsewhere (e.g. via Save As); do not clobber
            // the active path with an older file in the default projects folder.
            return;
          }
        }
      }

      recordRecentProject(
        id: id,
        name: name,
        filePath: file.path,
        createdAtIso: createdAtIso,
        updatedAtIso: updatedAtIso,
        width: width,
        height: height,
        fpsNum: fpsNum,
        fpsDen: fpsDen,
        thumbnailPath: thumbPath,
      );
    } catch (_) {
      // Skip malformed project files
    }
  }

  List<RecentProjectEntry> getRecentProjects({int limit = 100}) {
    final db = _db;
    if (db == null) return const [];
    discoverExistingProjects();
    final rows = db.select(
      '''
      SELECT id, name, file_path, updated_at, created_at, width, height, fps_num, fps_den, thumbnail_path, folder_id
      FROM recent_projects
      ORDER BY updated_at DESC
      LIMIT ?
      ''',
      [limit],
    );
    return rows.map((r) {
      final filePath = r['file_path'] as String;
      final file = File(filePath);
      final exists = file.existsSync();
      return RecentProjectEntry(
        id: r['id'] as String,
        name: r['name'] as String,
        filePath: filePath,
        updatedAtIso: r['updated_at'] as String,
        createdAtIso:
            (r['created_at'] as String?) ?? (r['updated_at'] as String),
        width: (r['width'] as int?) ?? 1920,
        height: (r['height'] as int?) ?? 1080,
        fpsNum: (r['fps_num'] as int?) ?? 30,
        fpsDen: (r['fps_den'] as int?) ?? 1,
        thumbnailPath: r['thumbnail_path'] as String?,
        folderId: r['folder_id'] as String?,
        isMissing: !exists,
      );
    }).toList();
  }

  void saveSetting(String key, String value) {
    _db?.execute(
      '''
      INSERT INTO app_settings (key, value) VALUES (?, ?)
      ON CONFLICT(key) DO UPDATE SET value = excluded.value;
      ''',
      [key, value],
    );
  }

  String? getSetting(String key) {
    final db = _db;
    if (db == null) return null;
    final rows =
        db.select('SELECT value FROM app_settings WHERE key = ?', [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  void deleteSetting(String key) {
    _db?.execute('DELETE FROM app_settings WHERE key = ?;', [key]);
  }

  void cacheMediaMeta({
    required String filePath,
    required int durationUs,
    required int width,
    required int height,
    String? thumbnailPath,
  }) {
    _db?.execute(
      '''
      INSERT INTO media_cache (file_path, duration_us, width, height, thumbnail_path, updated_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(file_path) DO UPDATE SET
        duration_us = excluded.duration_us,
        width = excluded.width,
        height = excluded.height,
        thumbnail_path = excluded.thumbnail_path,
        updated_at = excluded.updated_at;
      ''',
      [
        filePath,
        durationUs,
        width,
        height,
        thumbnailPath,
        DateTime.now().toIso8601String(),
      ],
    );
  }

  void saveAiAnalysisCache({
    required String filePath,
    required String transcriptJson,
    required String highlightsJson,
    required String scenesJson,
  }) {
    _db?.execute(
      '''
      INSERT INTO ai_analysis_cache (file_path, transcript_json, highlights_json, scenes_json, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(file_path) DO UPDATE SET
        transcript_json = excluded.transcript_json,
        highlights_json = excluded.highlights_json,
        scenes_json = excluded.scenes_json,
        updated_at = excluded.updated_at;
      ''',
      [
        filePath,
        transcriptJson,
        highlightsJson,
        scenesJson,
        DateTime.now().toIso8601String(),
      ],
    );
  }

  Map<String, String>? getAiAnalysisCache(String filePath) {
    final db = _db;
    if (db == null) return null;
    final rows = db.select(
      '''
      SELECT transcript_json, highlights_json, scenes_json, updated_at
      FROM ai_analysis_cache
      WHERE file_path = ?;
      ''',
      [filePath],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return {
      'transcriptJson': r['transcript_json'] as String,
      'highlightsJson': r['highlights_json'] as String,
      'scenesJson': r['scenes_json'] as String,
      'updatedAt': r['updated_at'] as String,
    };
  }

  void dispose() {
    _db?.close();
    _db = null;
  }
}
