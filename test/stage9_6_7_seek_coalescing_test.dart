import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/state/playback_provider.dart';

void main() {
  testWidgets(
      'PlaybackNotifier coalesces rapid seeks to at most one engine seek per frame and flushes immediately on release',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(playbackProvider.notifier);
    notifier.debugEngineSeekCount = 0;

    // Simulate 10 rapid pointer events inside a single UI frame.
    for (int i = 1; i <= 10; i++) {
      notifier.seekUs(i * 100000);
    }

    // Playhead UI value reflects the latest position immediately, while only
    // the leading-edge seek was dispatched synchronously in this frame.
    expect(notifier.playheadUs.value, 1000000);
    expect(notifier.debugEngineSeekCount, 1);

    // Pumping one frame dispatches the single coalesced trailing target.
    await tester.pump();
    expect(notifier.debugEngineSeekCount, 2);

    // A second burst flushed explicitly on pointer release dispatches
    // immediately without waiting for the next frame.
    notifier.seekUs(1100000); // leading edge
    notifier.seekUs(1200000); // queued
    notifier.seekUs(1300000); // replaces queued
    expect(notifier.debugEngineSeekCount, 3);

    notifier.flushPendingSeek();
    expect(notifier.playheadUs.value, 1300000);
    expect(notifier.debugEngineSeekCount, 4);

    // Next frame should not re-dispatch an already flushed target.
    await tester.pump();
    expect(notifier.debugEngineSeekCount, 4);
  });
}
