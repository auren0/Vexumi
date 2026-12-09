import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/data/project_repository.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/main.dart';
import 'package:vexumi/native/engine_controller.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/project_provider.dart';
import 'package:vexumi/state/settings_provider.dart';

class _CountingCache extends SqliteCacheService {
  int writes = 0;

  @override
  void saveSetting(String key, String value) {
    writes++;
    super.saveSetting(key, value);
  }
}

void main() {
  testWidgets('panel drag does not persist on every pointer event',
      (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final tmp = Directory.systemTemp.createTempSync('vexumi_resize_');
    final cache = _CountingCache();
    await tester.runAsync(() => cache.init(overrideDirectory: tmp.path));
    final engine = EngineController(
      initialWidth: 320,
      initialHeight: 180,
      cacheBudgetMb: 32,
    );
    addTearDown(() async {
      engine.dispose();
      cache.dispose();
      await tester.runAsync(() async {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          projectRepositoryProvider.overrideWithValue(ProjectRepository(cache)),
          engineControllerProvider.overrideWithValue(engine),
        ],
        child: const VexumiApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final container = ProviderScope.containerOf(
      tester.element(find.byType(VexumiApp)),
    );
    await tester.runAsync(() => container
        .read(projectProvider.notifier)
        .createAndOpenProject(name: 'Resize Test'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Adaptive toolbar: none of these widths may overflow.
    for (final width in [920.0, 1000.0, 1120.0, 1260.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pump();
      expect(tester.takeException(), isNull,
          reason: 'toolbar overflowed at width $width');
    }
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pump();

    final handles = find.byWidgetPredicate(
      (w) => w is MouseRegion && w.cursor == SystemMouseCursors.resizeLeftRight,
    );
    expect(handles, findsNWidgets(2));

    var settingsNotifications = 0;
    container.listen(settingsProvider, (_, _) => settingsNotifications++,
        fireImmediately: false);

    final start = tester.getCenter(handles.first);
    final gesture = await tester.startGesture(start);
    // Several pointer moves, matching the frequency of a real drag.
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(5, 0));
      await tester.pump();
    }
    expect(cache.writes, 0,
        reason: 'panel sizes must not be written to SQLite per pointer event');
    expect(settingsNotifications, 0,
        reason: 'splitter movement must not rebuild the settings provider tree');

    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(cache.writes, 1, reason: 'exactly one write on drag end');
    expect(settingsNotifications, 1,
        reason: 'exactly one settings update on drag end');
    final persisted = double.parse(cache.getSetting('left_panel_width')!);
    // 12 * 5px minus the gesture recognizer's touch slop.
    expect(persisted, greaterThan(290));
    expect(container.read(settingsProvider).leftPanelWidth, persisted);
    expect(persisted, closeTo(330, 0.5));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
