import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/core/time/rational_time.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/domain/models/clip.dart';
import 'package:vexumi/domain/models/effects.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/playback_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/preview/video_preview_pane.dart';

class _Engine extends EngineController {
  _Engine() : super(initialWidth: 320, initialHeight: 180, cacheBudgetMb: 32);

  @override
  bool get isNativeReady => false;
}

const _guideX = ValueKey('snap-guide-x');
const _guideY = ValueKey('snap-guide-y');

void main() {
  late Directory directory;
  late SqliteCacheService cache;
  late _Engine engine;
  late ProviderContainer container;
  late ProjectNotifier project;

  setUp(() async {
    directory = Directory.systemTemp.createTempSync('vexumi-snap-');
    cache = SqliteCacheService();
    await cache.init(overrideDirectory: directory.path);
    cache.saveSetting('autosave_enabled', 'false');
    engine = _Engine();
    container = ProviderContainer(
      overrides: [
        sqliteCacheProvider.overrideWithValue(cache),
        engineControllerProvider.overrideWithValue(engine),
      ],
    );
    container.read(settingsProvider);
    project = container.read(projectProvider.notifier);
    project.newProject(asDraft: true);
  });

  tearDown(() {
    container.dispose();
    engine.dispose();
    cache.dispose();
    directory.deleteSync(recursive: true);
  });

  TimelineClip clip() => container
      .read(projectProvider)
      .project
      .clipById(container.read(playbackProvider).selectedClipId)!;

  /// A text clip placed off centre, shown in a preview of the given project
  /// format. Returns the preview's size in screen pixels.
  Future<Size> open(
    WidgetTester tester, {
    int width = 1920,
    int height = 1080,
  }) async {
    project.updateProjectSettings(
      name: 'Snap',
      width: width,
      height: height,
      fps: const FrameRate(30, 1),
    );
    project.addTextClip(content: 'Title');
    project.updateClip(
      clip().copyWith(
        transform: const ClipTransform(posX: 0.3, posY: 0.4),
      ),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildVexumiTheme(),
          home: const Scaffold(body: VideoPreviewPane()),
        ),
      ),
    );
    return tester.getSize(find.byType(AspectRatio).first);
  }

  Future<TestGesture> grab(WidgetTester tester) async {
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(AspectRatio).first),
      kind: PointerDeviceKind.mouse,
    );
    // Start the gesture and come back, so later moves count from here.
    await gesture.moveBy(const Offset(10, 0));
    await gesture.moveBy(const Offset(-10, 0));
    await tester.pump();
    return gesture;
  }

  for (final format in const [(1920, 1080), (1080, 1920)]) {
    testWidgets('text sticks to the centre and one drag is one undo '
        '(${format.$1}x${format.$2})', (tester) async {
      final size = await open(tester, width: format.$1, height: format.$2);
      final gesture = await grab(tester);

      // 5 screen pixels short of the vertical centre line: sticks.
      await gesture.moveBy(Offset(-0.3 * size.width / 2 + 5, 0));
      await tester.pump();
      expect(clip().transform.posX, 0);
      expect(clip().transform.posY, 0.4);
      expect(find.byKey(_guideX), findsOneWidget);
      expect(find.byKey(_guideY), findsNothing);

      // Both axes.
      await gesture.moveBy(Offset(0, -0.4 * size.height / 2 - 4));
      await tester.pump();
      expect(clip().transform.posX, 0);
      expect(clip().transform.posY, 0);
      expect(find.byKey(_guideY), findsOneWidget);

      // 20 pixels past the line: released, exactly where the pointer put it.
      await gesture.moveBy(const Offset(15, 0));
      await tester.pump();
      expect(clip().transform.posX, closeTo(20 * 2 / size.width, 1e-9));
      expect(find.byKey(_guideX), findsNothing);
      expect(clip().transform.posY, 0);

      await gesture.up();
      await tester.pump();
      expect(find.byKey(_guideY), findsNothing);

      project.undo();
      expect(clip().transform.posX, 0.3);
      expect(clip().transform.posY, 0.4);
    });
  }

  testWidgets('the threshold is in screen pixels', (tester) async {
    final size = await open(tester);
    final gesture = await grab(tester);
    await gesture.moveBy(Offset(-0.3 * size.width / 2 + 10, 0));
    await tester.pump();
    expect(clip().transform.posX, closeTo(10 * 2 / size.width, 1e-9));
    expect(find.byKey(_guideX), findsNothing);
    await gesture.up();
  });

  testWidgets('Alt turns sticking off while it is held', (tester) async {
    final size = await open(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    final gesture = await grab(tester);
    await gesture.moveBy(Offset(-0.3 * size.width / 2 + 3, 0));
    await tester.pump();
    expect(clip().transform.posX, closeTo(3 * 2 / size.width, 1e-9));
    expect(find.byKey(_guideX), findsNothing);
    await gesture.up();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  });
}
