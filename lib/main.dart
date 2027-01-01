import 'dart:async';
import 'dart:ui' show AppExitResponse;
import 'dart:ui' as ui show Image;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/l10n/app_localizations.dart';
import 'core/theme/vexumi_theme.dart';
import 'integrations/publish_queue.dart';
import 'integrations/publish_scheduler.dart';
import 'integrations/platform_integrations_service.dart';
import 'state/project_provider.dart';
import 'state/settings_provider.dart';
import 'ui/shell/editor_workspace.dart';
import 'ui/shell/main_menu_screen.dart';
import 'ui/widgets/dialogs/publish_queue_view.dart';

void configureVexumiImageCache() {
  try {
    final cache = PaintingBinding.instance.imageCache;
    cache.maximumSize = 150;
    cache.maximumSizeBytes = 48 << 20;
  } catch (_) {}
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  configureVexumiImageCache();
  runApp(const ProviderScope(child: VexumiApp()));
}

class VexumiApp extends ConsumerWidget {
  const VexumiApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appVisual = ref.watch(settingsProvider.select(
      (s) => (
        themeMode: s.themeMode,
        fontFamily: s.fontFamily,
        language: s.language,
      ),
    ));
    return MaterialApp(
      title: 'Vexumi Studio',
      debugShowCheckedModeBanner: false,
      theme: buildVexumiTheme(
        themeMode: appVisual.themeMode,
        fontFamily: appVisual.fontFamily,
      ),
      // Switch ThemeData in one build and cross-fade the previous GPU frame
      // over kThemeAnimationDuration (200 ms) inside _ThemeTransitionHost so
      // the visual transition stays identical without ~40 full-tree rebuilds.
      themeAnimationDuration: Duration.zero,
      locale: Locale(appVisual.language == AppLanguage.ru ? 'ru' : 'en'),
      supportedLocales: const [Locale('ru'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      builder: (context, child) => _ThemeTransitionHost(
        themeMode: appVisual.themeMode,
        child: child ?? const SizedBox.shrink(),
      ),
      home: const AppRootShell(),
    );
  }
}

/// Smoothly cross-fades between themes over [kThemeAnimationDuration] (200 ms)
/// using a GPU-side snapshot of the previous frame, avoiding ~40 full-tree
/// widget rebuilds per theme switch while preserving identical visuals and
/// uninterrupted input/accessibility.
class _ThemeTransitionHost extends StatefulWidget {
  const _ThemeTransitionHost({
    required this.themeMode,
    required this.child,
  });

  final AppThemeMode themeMode;
  final Widget child;

  @override
  State<_ThemeTransitionHost> createState() => _ThemeTransitionHostState();
}

class _ThemeTransitionHostState extends State<_ThemeTransitionHost>
    with SingleTickerProviderStateMixin {
  final GlobalKey _boundaryKey = GlobalKey();
  late final AnimationController _controller;
  late final Animation<double> _fadeOut;
  ui.Image? _snapshot;
  Size? _snapshotSize;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: kThemeAnimationDuration,
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted) {
          setState(_clearSnapshot);
        }
      });
    _fadeOut = Tween<double>(begin: 1.0, end: 0.0).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOut),
    );
  }

  void _clearSnapshot() {
    _snapshot?.dispose();
    _snapshot = null;
    _snapshotSize = null;
  }

  @override
  void didUpdateWidget(covariant _ThemeTransitionHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.themeMode != widget.themeMode) {
      final ro = _boundaryKey.currentContext?.findRenderObject();
      if (ro is RenderRepaintBoundary &&
          ro.attached &&
          ro.hasSize &&
          ro.size.width > 0 &&
          ro.size.height > 0 &&
          !ro.debugNeedsPaint) {
        try {
          final dpr = MediaQuery.devicePixelRatioOf(context);
          final captured = ro.toImageSync(pixelRatio: dpr);
          _clearSnapshot();
          _snapshot = captured;
          _snapshotSize = ro.size;
          _controller.forward(from: 0.0);
        } catch (_) {
          _clearSnapshot();
        }
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _clearSnapshot();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final currentSize = MediaQuery.sizeOf(context);
    if (_snapshot != null &&
        _snapshotSize != null &&
        currentSize != _snapshotSize) {
      _controller.stop();
      _clearSnapshot();
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          key: _boundaryKey,
          child: widget.child,
        ),
        if (_snapshot != null)
          Positioned.fill(
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: FadeTransition(
                  opacity: _fadeOut,
                  child: RawImage(
                    image: _snapshot,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.none,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class AppRootShell extends ConsumerStatefulWidget {
  const AppRootShell({super.key});

  @override
  ConsumerState<AppRootShell> createState() => _AppRootShellState();
}

class _AppRootShellState extends ConsumerState<AppRootShell> {
  static const MethodChannel _windowLifecycle =
      MethodChannel('vexumi/window_lifecycle');

  bool _recoveryDialogShown = false;
  late final AppLifecycleListener _lifecycleListener;
  PublishScheduler? _publishScheduler;
  Set<String> _alertedJobs = const {};
  final _publishNotice = PublishNoticeHost();
  bool _exitPromptOpen = false;

  @override
  void initState() {
    super.initState();
    configureVexumiImageCache();
    ref.listenManual(publishQueueProvider, (_, next) => _notifyQueue(next));
    _lifecycleListener = AppLifecycleListener(
      onExitRequested: _handleExitRequested,
    );
    _windowLifecycle.setMethodCallHandler((call) async {
      if (call.method == 'requestClose') {
        if (!await _confirmExitWithScheduledJobs()) return false;
        await _stopPublishScheduler();
        await ref.read(projectProvider.notifier).prepareForShutdown()
            .timeout(const Duration(seconds: 8), onTimeout: () => false);
        return true;
      }
      if (call.method == 'systemEvent' && call.arguments is String) {
        ref
            .read(publishSchedulerProvider.notifier)
            .onSystemEvent(call.arguments as String);
      }
      return null;
    });
    Future.microtask(() async {
      await ref.read(projectProvider.notifier).initializeApp();
      if (!mounted) return;
      // Scheduled publications run only while Vexumi is open.
      ref.read(publishQueueProvider.notifier).refresh();
      final scheduler = ref.read(publishSchedulerProvider.notifier);
      _publishScheduler = scheduler;
      scheduler.start();
    });
  }

  /// Asks a running scheduled transfer to stop; its attempt is reconciled on
  /// the next start, never sent again blindly.
  Future<void> _stopPublishScheduler() => ref
      .read(publishSchedulerProvider.notifier)
      .stop()
      .timeout(const Duration(seconds: 6), onTimeout: () {});

  /// In-app notice and taskbar flash when a job needs the user or a reminder
  /// is due. Each job state is announced once.
  void _notifyQueue(PublishQueueState queue) {
    if (!queue.loaded) return;
    final waiting = publishJobsNeedingUser(queue.jobs).toList();
    final keys = {
      for (final job in waiting)
        '${job.id}:${job.state.name}:${job.attention?.name}',
    };
    final fresh = waiting
        .where((job) => !_alertedJobs.contains(
              '${job.id}:${job.state.name}:${job.attention?.name}',
            ))
        .toList();
    _alertedJobs = keys;
    if (fresh.isEmpty || !mounted) return;
    unawaited(
      _windowLifecycle
          .invokeMethod<bool>('flashTaskbar')
          .then<void>((_) {}, onError: (Object _) {}),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final isRu = ref.read(settingsProvider).language == AppLanguage.ru;
      final first = fresh.first;
      final reminder = first.mode == PublishJobMode.reminder &&
          first.state == PublishJobState.due;
      final text = fresh.length > 1
          ? (isRu
              ? 'Публикации требуют внимания: ${fresh.length}'
              : 'Publications need your attention: ${fresh.length}')
          : reminder
          ? (isRu
              ? 'Пора опубликовать: ${publishJobTitle(first)} (${publishDestinationName(first.destination, true)})'
              : 'Time to publish: ${publishJobTitle(first)} (${publishDestinationName(first.destination, false)})')
          : '${publishJobTitle(first)}: ${publishAttentionName(first.attention ?? PublishJobAttention.validation, isRu)}';
      // Above any open dialog, so it is seen and announced in Publish Studio.
      _publishNotice.show(
        context,
        text: text,
        actionLabel: isRu ? 'Открыть очередь' : 'Open queue',
        closeLabel: isRu ? 'Закрыть уведомление' : 'Dismiss notice',
        onAction: () => showPublishQueueDialog(context),
      );
    });
  }

  /// Local schedules do not run while Vexumi is closed: warn before closing
  /// during a transfer or shortly before a scheduled job.
  Future<bool> _confirmExitWithScheduledJobs() async {
    if (!mounted || _exitPromptOpen) return !_exitPromptOpen;
    if (!ref.read(publishSchedulerProvider).active) return true;
    final jobs = publishJobsBlockingExit(
      ref.read(publishQueueProvider).jobs,
      ref.read(publishClockProvider).nowUtc(),
    );
    if (jobs.isEmpty) return true;
    final isRu = ref.read(settingsProvider).language == AppLanguage.ru;
    _exitPromptOpen = true;
    try {
      final stay = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(isRu ? 'Запланированные публикации' : 'Scheduled publications'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isRu
                      ? 'Пока Vexumi закрыт, локальные публикации не отправляются. Идущая отправка будет остановлена и проверена при следующем запуске.'
                      : 'Local publications are not sent while Vexumi is closed. A running transfer stops and is checked at the next start.',
                ),
                const SizedBox(height: 8),
                for (final job in jobs.take(5))
                  Text(
                    '• ${publishJobTitle(job)} · ${publishDestinationName(job.destination, isRu)} · '
                    '${job.state == PublishJobState.running ? publishJobStateName(job.state, isRu) : publishScheduleText(job.schedule, isRu)}',
                  ),
                if (jobs.length > 5) Text('… +${jobs.length - 5}'),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(isRu ? 'Всё равно закрыть' : 'Close anyway'),
            ),
            FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(isRu ? 'Остаться в Vexumi' : 'Stay in Vexumi'),
            ),
          ],
        ),
      );
      return stay == false;
    } finally {
      _exitPromptOpen = false;
    }
  }

  Future<AppExitResponse> _handleExitRequested() async {
    if (!await _confirmExitWithScheduledJobs()) {
      return AppExitResponse.cancel;
    }
    try {
      await _stopPublishScheduler();
      await ref.read(projectProvider.notifier).prepareForShutdown()
          .timeout(const Duration(seconds: 8), onTimeout: () => false);
      // If saving failed, the session marker is kept so the next launch can
      // offer crash recovery. The window still closes normally.
      return AppExitResponse.exit;
    } catch (_) {
      return AppExitResponse.exit;
    }
  }

  String _formatRecoveryTime(DateTime time) {
    final local = time.toLocal();
    String p2(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${p2(local.month)}-${p2(local.day)} '
        '${p2(local.hour)}:${p2(local.minute)}:${p2(local.second)}';
  }

  @override
  void dispose() {
    _windowLifecycle.setMethodCallHandler(null);
    _lifecycleListener.dispose();
    _publishScheduler?.halt();
    _publishNotice.hide();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shell = ref.watch(projectProvider.select(
      (st) => (isEditorOpen: st.isEditorOpen, recovery: st.recoveryCandidate),
    ));
    final language = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(language);
    final c = VexumiColors.of(context);

    final recovery = shell.recovery;
    if (recovery != null && !_recoveryDialogShown) {
      _recoveryDialogShown = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final backupLabel = _formatRecoveryTime(recovery.backupModifiedAt);
        final projectName = recovery.project.name;
        final warning = recovery.isOlderThanSavedFile
            ? (s.isRu
                ? '\n\nВнимание: файл проекта был сохранён позже этой резервной копии. Восстановленная версия откроется как несохранённая и не перезапишет файл без вашего сохранения.'
                : '\n\nWarning: the project file was saved after this backup. The restored version opens as unsaved work and will not overwrite the file until you save it.')
            : '';
        showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: Text(s.recoveryPromptTitle),
            content: Text(
              '${s.recoveryPromptBody}\n\n'
              '${s.isRu ? 'Проект' : 'Project'}: $projectName\n'
              '${s.isRu ? 'Резервная копия' : 'Backup'}: $backupLabel'
              '$warning',
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  ref.read(projectProvider.notifier).discardRecovery();
                },
                child: Text(s.discard),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: c.primary,
                  foregroundColor: c.onPrimary,
                ),
                onPressed: () {
                  Navigator.of(ctx).pop();
                  ref.read(projectProvider.notifier).restoreRecovery();
                },
                child: Text(s.restore),
              ),
            ],
          ),
        );
      });
    }

    if (shell.isEditorOpen) {
      return const EditorWorkspace();
    }
    return const MainMenuScreen();
  }
}
