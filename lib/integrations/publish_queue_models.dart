import 'publish_models.dart';
import 'publish_transfer.dart';
import 'verified_publish_media.dart';

/// How a queued publication reaches the platform.
enum PublishJobMode {
  /// The platform publishes at the scheduled time (YouTube `status.publishAt`).
  platformScheduled,

  /// Vexumi starts the existing adapter at the scheduled time, only while the
  /// application is running and the computer is awake.
  localScheduled,

  /// Vexumi only reminds the user to publish manually.
  reminder,
}

enum PublishJobState {
  scheduled,
  paused,
  due,
  running,
  cancelRequested,
  waitingRetry,
  needsAttention,
  platformScheduled,
  published,
  deliveredToInbox,
  manuallyCompleted,
  failed,
  cancelled,
  skipped;

  bool get isTerminal => const {
    published,
    deliveredToInbox,
    manuallyCompleted,
    failed,
    cancelled,
    skipped,
  }.contains(this);

  /// Released states no longer reserve the video for its account and platform.
  bool get releasesDedupe => const {failed, cancelled, skipped}.contains(this);

  /// States in which time, metadata and policy may still be edited.
  bool get editable => const {scheduled, paused, needsAttention}.contains(this);
}

enum PublishJobAttention {
  reconciliation,
  authorization,
  validation,
  configuration,
  fileChanged,
  fileMissing,
  insufficientSpace,
  quota,
  missed,
  clockChanged,
  creatorInfoChanged,
  timeZoneChanged,
}

enum PublishDstResolution { exact, earlier, later, shiftedForward }

enum MissedPolicyKind { ask, runIfWithin, skip }

class MissedPolicy {
  const MissedPolicy.ask() : kind = MissedPolicyKind.ask, window = Duration.zero;
  const MissedPolicy.skip()
    : kind = MissedPolicyKind.skip,
      window = Duration.zero;
  const MissedPolicy.runIfWithin(this.window)
    : kind = MissedPolicyKind.runIfWithin;

  final MissedPolicyKind kind;
  final Duration window;

  PublishJson toJson() => {
    'kind': kind.name,
    if (kind == MissedPolicyKind.runIfWithin) 'windowMinutes': window.inMinutes,
  };

  factory MissedPolicy.fromJson(PublishJson? json) =>
      switch (MissedPolicyKind.values.asNameMap()[json?['kind']]) {
        MissedPolicyKind.skip => const MissedPolicy.skip(),
        MissedPolicyKind.runIfWithin => MissedPolicy.runIfWithin(
          Duration(minutes: json?['windowMinutes'] as int? ?? 0),
        ),
        _ => const MissedPolicy.ask(),
      };

  @override
  bool operator ==(Object other) =>
      other is MissedPolicy && other.kind == kind && other.window == window;

  @override
  int get hashCode => Object.hash(kind, window);
}

/// The UTC instant is authoritative. The zone and wall time keep what the user
/// entered so a change of time zone rules can be detected and shown.
class PublishSchedule {
  PublishSchedule({
    required DateTime instantUtc,
    required this.timeZoneId,
    required this.wallTime,
    required this.offsetMinutes,
    this.dstResolution = PublishDstResolution.exact,
  }) : instantUtc = instantUtc.toUtc();

  final DateTime instantUtc;
  final String timeZoneId;

  /// Local wall time as entered, `YYYY-MM-DDTHH:MM[:SS]` without an offset.
  final String wallTime;
  final int offsetMinutes;
  final PublishDstResolution dstResolution;

  PublishJson toJson() => {
    'instantUtc': instantUtc.toIso8601String(),
    'timeZoneId': timeZoneId,
    'wallTime': wallTime,
    'offsetMinutes': offsetMinutes,
    'dstResolution': dstResolution.name,
  };

  factory PublishSchedule.fromJson(PublishJson json) => PublishSchedule(
    instantUtc: DateTime.parse(json['instantUtc'] as String),
    timeZoneId: json['timeZoneId'] as String,
    wallTime: json['wallTime'] as String,
    offsetMinutes: json['offsetMinutes'] as int,
    dstResolution:
        PublishDstResolution.values.asNameMap()[json['dstResolution']] ??
        PublishDstResolution.exact,
  );

  @override
  bool operator ==(Object other) =>
      other is PublishSchedule &&
      other.instantUtc == instantUtc &&
      other.timeZoneId == timeZoneId &&
      other.wallTime == wallTime &&
      other.offsetMinutes == offsetMinutes &&
      other.dstResolution == dstResolution;

  @override
  int get hashCode => Object.hash(
    instantUtc,
    timeZoneId,
    wallTime,
    offsetMinutes,
    dstResolution,
  );
}

class PublishJob {
  const PublishJob({
    required this.id,
    required this.draftId,
    required this.attemptId,
    required this.destination,
    required this.operation,
    required this.accountId,
    required this.mode,
    required this.schedule,
    required this.state,
    required this.filePath,
    required this.fingerprint,
    required this.metadataSnapshot,
    required this.createdAt,
    required this.updatedAt,
    this.attention,
    this.consentAt,
    this.retryCount = 0,
    this.maxRetries = 3,
    this.reconcileChecks = 0,
    this.nextRunUtc,
    this.missedPolicy = const MissedPolicy.ask(),
    this.lastError,
    this.localCopy,
    this.revision = 0,
  });

  final String id;
  final String draftId;

  /// Stable id of the [PublishAttempt] this job owns. It changes only when a
  /// failed attempt created no remote state and a new attempt is safe.
  final String attemptId;
  final PublishDestination destination;
  final PublishOperation operation;
  final String accountId;
  final PublishJobMode mode;
  final PublishSchedule schedule;
  final PublishJobState state;
  final PublishJobAttention? attention;
  final String filePath;
  final PublishFileFingerprint fingerprint;

  /// Same keys as [PublishAttempt.confirmedMetadata].
  final Map<String, Object?> metadataSnapshot;
  final DateTime? consentAt;
  final int retryCount;
  final int maxRetries;

  /// Automatic status checks of an uncertain remote operation.
  final int reconcileChecks;
  final DateTime? nextRunUtc;
  final MissedPolicy missedPolicy;
  final String? lastError;

  /// Optional private MP4 copy in `vexumi_data/publish-copies`. When present
  /// the scheduler sends it instead of [filePath]; it is removed when the job
  /// finishes.
  final PublishLocalCopy? localCopy;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Optimistic concurrency counter. 0 means not stored yet.
  final int revision;

  DateTime get runAtUtc => nextRunUtc ?? schedule.instantUtc;

  String get dedupeKey => publishDedupeKey(
    destination,
    accountId,
    fingerprint.sha256Hex,
  );

  PublishJob copyWith({
    String? attemptId,
    PublishSchedule? schedule,
    PublishJobState? state,
    PublishJobAttention? attention,
    bool clearAttention = false,
    Map<String, Object?>? metadataSnapshot,
    DateTime? consentAt,
    int? retryCount,
    int? reconcileChecks,
    DateTime? nextRunUtc,
    bool clearNextRun = false,
    MissedPolicy? missedPolicy,
    String? lastError,
    bool clearError = false,
    bool clearLocalCopy = false,
    DateTime? updatedAt,
    int? revision,
  }) => PublishJob(
    id: id,
    draftId: draftId,
    attemptId: attemptId ?? this.attemptId,
    destination: destination,
    operation: operation,
    accountId: accountId,
    mode: mode,
    schedule: schedule ?? this.schedule,
    state: state ?? this.state,
    attention: clearAttention ? null : attention ?? this.attention,
    filePath: filePath,
    fingerprint: fingerprint,
    metadataSnapshot: metadataSnapshot ?? this.metadataSnapshot,
    consentAt: consentAt ?? this.consentAt,
    retryCount: retryCount ?? this.retryCount,
    maxRetries: maxRetries,
    reconcileChecks: reconcileChecks ?? this.reconcileChecks,
    nextRunUtc: clearNextRun ? null : nextRunUtc ?? this.nextRunUtc,
    missedPolicy: missedPolicy ?? this.missedPolicy,
    lastError: clearError ? null : lastError ?? this.lastError,
    localCopy: clearLocalCopy ? null : localCopy,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    revision: revision ?? this.revision,
  );

  PublishJson toJson() => {
    'schemaVersion': 1,
    'id': id,
    'draftId': draftId,
    'attemptId': attemptId,
    'destination': destination.name,
    'operation': operation.name,
    'accountId': accountId,
    'mode': mode.name,
    'schedule': schedule.toJson(),
    'state': state.name,
    'attention': attention?.name,
    'filePath': filePath,
    'fingerprint': fingerprint.toJson(),
    'metadataSnapshot': metadataSnapshot,
    'consentAt': consentAt?.toUtc().toIso8601String(),
    'retryCount': retryCount,
    'maxRetries': maxRetries,
    'reconcileChecks': reconcileChecks,
    'nextRunUtc': nextRunUtc?.toUtc().toIso8601String(),
    'missedPolicy': missedPolicy.toJson(),
    'lastError': lastError,
    if (localCopy != null) 'localCopy': localCopy!.toJson(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  /// [revision] lives in its own SQLite column and is supplied by the reader.
  factory PublishJob.fromJson(PublishJson json, {int revision = 0}) {
    if (json['schemaVersion'] != 1) {
      throw const FormatException('Unsupported publish queue schema');
    }
    DateTime? date(String key) =>
        DateTime.tryParse(json[key] as String? ?? '')?.toUtc();
    return PublishJob(
      id: json['id'] as String,
      draftId: json['draftId'] as String,
      attemptId: json['attemptId'] as String,
      destination: PublishDestination.values.byName(
        json['destination'] as String,
      ),
      operation: PublishOperation.values.byName(json['operation'] as String),
      accountId: json['accountId'] as String,
      mode: PublishJobMode.values.byName(json['mode'] as String),
      schedule: PublishSchedule.fromJson(json['schedule'] as PublishJson),
      state: PublishJobState.values.byName(json['state'] as String),
      attention: PublishJobAttention.values.asNameMap()[json['attention']],
      filePath: json['filePath'] as String,
      fingerprint: PublishFileFingerprint.fromJson(
        json['fingerprint'] as PublishJson,
      ),
      metadataSnapshot: Map.unmodifiable(
        json['metadataSnapshot'] as PublishJson? ?? const {},
      ),
      consentAt: date('consentAt'),
      retryCount: json['retryCount'] as int? ?? 0,
      maxRetries: json['maxRetries'] as int? ?? 3,
      reconcileChecks: json['reconcileChecks'] as int? ?? 0,
      nextRunUtc: date('nextRunUtc'),
      missedPolicy: MissedPolicy.fromJson(json['missedPolicy'] as PublishJson?),
      lastError: json['lastError'] as String?,
      localCopy: json['localCopy'] == null
          ? null
          : PublishLocalCopy.fromJson(json['localCopy'] as PublishJson),
      createdAt: date('createdAt')!,
      updatedAt: date('updatedAt')!,
      revision: revision,
    );
  }
}

/// Verified private copy of the confirmed MP4 owned by one job.
class PublishLocalCopy {
  const PublishLocalCopy(this.path, this.fingerprint);
  final String path;

  /// Same SHA-256 and size as the job fingerprint; its own modification time.
  final PublishFileFingerprint fingerprint;

  PublishJson toJson() => {'path': path, ...fingerprint.toJson()};

  factory PublishLocalCopy.fromJson(PublishJson json) => PublishLocalCopy(
    json['path'] as String,
    PublishFileFingerprint.fromJson(json),
  );
}

/// Append-only history entry of a job.
class PublishJobEvent {
  const PublishJobEvent({
    required this.jobId,
    required this.at,
    required this.to,
    required this.reason,
    this.from,
    this.attention,
    this.attemptState,
    this.httpStatus,
    this.message,
  });

  final String jobId;
  final DateTime at;
  final PublishJobState? from;
  final PublishJobState to;
  final String reason;
  final PublishJobAttention? attention;
  final PublishOperationState? attemptState;
  final int? httpStatus;
  final String? message;

  PublishJson toJson() => {
    'jobId': jobId,
    'at': at.toUtc().toIso8601String(),
    'from': from?.name,
    'to': to.name,
    'reason': reason,
    'attention': attention?.name,
    'attemptState': attemptState?.name,
    'http': httpStatus,
    'message': message,
  };

  factory PublishJobEvent.fromJson(PublishJson json) => PublishJobEvent(
    jobId: json['jobId'] as String,
    at: DateTime.parse(json['at'] as String).toUtc(),
    from: PublishJobState.values.asNameMap()[json['from']],
    to: PublishJobState.values.byName(json['to'] as String),
    reason: json['reason'] as String,
    attention: PublishJobAttention.values.asNameMap()[json['attention']],
    attemptState: PublishOperationState.values.asNameMap()[json['attemptState']],
    httpStatus: json['http'] as int?,
    message: json['message'] as String?,
  );
}

/// The job was changed by someone else since it was read.
class PublishJobConflict implements Exception {
  const PublishJobConflict(this.jobId);
  final String jobId;
  @override
  String toString() => 'PublishJobConflict($jobId)';
}

/// Another active job already reserves this video for the account and platform.
class PublishJobDuplicate implements Exception {
  const PublishJobDuplicate(this.dedupeKey);
  final String dedupeKey;
  @override
  String toString() => 'PublishJobDuplicate($dedupeKey)';
}

/// The stored queue schema is newer than this build understands.
class PublishQueueReadOnly implements Exception {
  const PublishQueueReadOnly();
  @override
  String toString() => 'PublishQueueReadOnly';
}

/// YouTube Video and Shorts share one group, matching the attempt-level
/// duplicate check in `executePublishOperation`.
String publishDedupeKey(
  PublishDestination destination,
  String accountId,
  String sha256Hex,
) => '${destination.isYouTube ? 'youtube' : destination.name}|$accountId|$sha256Hex';

/// Modes each destination supports. Only YouTube has an official server-side
/// publish time.
Set<PublishJobMode> publishJobModesFor(PublishDestination destination) =>
    switch (destination) {
      PublishDestination.youtubeVideo || PublishDestination.youtubeShorts => {
        PublishJobMode.platformScheduled,
        PublishJobMode.localScheduled,
        PublishJobMode.reminder,
      },
      PublishDestination.tiktok || PublishDestination.instagramReels => {
        PublishJobMode.localScheduled,
        PublishJobMode.reminder,
      },
      PublishDestination.localFile => const {},
    };

const Map<PublishJobState, Set<PublishJobState>> _publishJobEdges = {
  PublishJobState.scheduled: {
    PublishJobState.scheduled,
    PublishJobState.paused,
    PublishJobState.due,
    PublishJobState.needsAttention,
    PublishJobState.cancelled,
    PublishJobState.skipped,
  },
  PublishJobState.paused: {
    PublishJobState.paused,
    PublishJobState.scheduled,
    PublishJobState.needsAttention,
    PublishJobState.cancelled,
    PublishJobState.skipped,
  },
  PublishJobState.due: {
    PublishJobState.running,
    PublishJobState.scheduled,
    PublishJobState.paused,
    PublishJobState.needsAttention,
    PublishJobState.manuallyCompleted,
    PublishJobState.cancelled,
    PublishJobState.skipped,
  },
  PublishJobState.running: {
    PublishJobState.cancelRequested,
    PublishJobState.platformScheduled,
    PublishJobState.published,
    PublishJobState.deliveredToInbox,
    PublishJobState.waitingRetry,
    PublishJobState.needsAttention,
    PublishJobState.failed,
    PublishJobState.cancelled,
    // Crash recovery when the attempt created no remote state.
    PublishJobState.due,
  },
  PublishJobState.cancelRequested: {
    PublishJobState.cancelled,
    PublishJobState.needsAttention,
    PublishJobState.platformScheduled,
    PublishJobState.published,
    PublishJobState.deliveredToInbox,
    PublishJobState.failed,
  },
  PublishJobState.waitingRetry: {
    PublishJobState.waitingRetry,
    PublishJobState.due,
    PublishJobState.paused,
    PublishJobState.needsAttention,
    PublishJobState.cancelled,
  },
  PublishJobState.needsAttention: {
    PublishJobState.needsAttention,
    PublishJobState.scheduled,
    PublishJobState.paused,
    PublishJobState.due,
    // Status check of an existing remote operation, never a new upload.
    PublishJobState.running,
    PublishJobState.platformScheduled,
    PublishJobState.published,
    PublishJobState.deliveredToInbox,
    PublishJobState.manuallyCompleted,
    PublishJobState.failed,
    PublishJobState.cancelled,
    PublishJobState.skipped,
  },
  // Self-edge: the next status check is moved while YouTube still waits.
  PublishJobState.platformScheduled: {
    PublishJobState.platformScheduled,
    PublishJobState.published,
    PublishJobState.needsAttention,
  },
  // A failed job can be queued again only with a new safe attempt.
  PublishJobState.failed: {PublishJobState.scheduled, PublishJobState.due},
};

/// YouTube needs time to receive and process the file before `publishAt`.
const publishPlatformLead = Duration(minutes: 15);

bool canTransitionPublishJob(PublishJobState from, PublishJobState to) =>
    _publishJobEdges[from]?.contains(to) ?? false;

/// Job state after the owned attempt reached [state]. [retryAllowed] is true
/// only when the attempt created no remote state and retries remain.
({PublishJobState state, PublishJobAttention? attention}) publishJobOutcome(
  PublishOperationState state, {
  required PublishJobMode mode,
  required bool retryAllowed,
}) => switch (state) {
  PublishOperationState.published => mode == PublishJobMode.platformScheduled
      ? (state: PublishJobState.platformScheduled, attention: null)
      : (state: PublishJobState.published, attention: null),
  PublishOperationState.deliveredToPlatformDraft => (
    state: PublishJobState.deliveredToInbox,
    attention: null,
  ),
  PublishOperationState.cancelled => (
    state: PublishJobState.cancelled,
    attention: null,
  ),
  PublishOperationState.failed => retryAllowed
      ? (state: PublishJobState.waitingRetry, attention: null)
      : (state: PublishJobState.failed, attention: null),
  PublishOperationState.authorizationRequired => (
    state: PublishJobState.needsAttention,
    attention: PublishJobAttention.authorization,
  ),
  PublishOperationState.validationRequired => (
    state: PublishJobState.needsAttention,
    attention: PublishJobAttention.validation,
  ),
  PublishOperationState.configurationRequired => (
    state: PublishJobState.needsAttention,
    attention: PublishJobAttention.configuration,
  ),
  // Anything still in flight or uncertain must be reconciled, never re-sent.
  _ => (
    state: PublishJobState.needsAttention,
    attention: PublishJobAttention.reconciliation,
  ),
};

abstract interface class PublishClock {
  DateTime nowUtc();

  /// Time since an arbitrary start that is not affected by clock changes.
  Duration monotonic();
}

class SystemPublishClock implements PublishClock {
  const SystemPublishClock();
  static final Stopwatch _watch = Stopwatch()..start();
  @override
  DateTime nowUtc() => DateTime.now().toUtc();
  @override
  Duration monotonic() => _watch.elapsed;
}
