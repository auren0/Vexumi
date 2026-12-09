import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

@immutable
class WindowDropState {
  const WindowDropState({
    this.isDragging = false,
    this.hoverPaths = const [],
    this.position = Offset.zero,
  });

  final bool isDragging;
  final List<String> hoverPaths;
  final Offset position;

  bool get hasUnsupportedFiles =>
      hoverPaths.isNotEmpty &&
      hoverPaths.any((path) => !WindowDropService.isSupportedPath(path));

  WindowDropState copyWith({
    bool? isDragging,
    List<String>? hoverPaths,
    Offset? position,
  }) {
    return WindowDropState(
      isDragging: isDragging ?? this.isDragging,
      hoverPaths: hoverPaths ?? this.hoverPaths,
      position: position ?? this.position,
    );
  }
}

typedef WindowFilesDroppedCallback = Future<void> Function(
  List<String> paths,
  Offset globalPosition,
);

class WindowDropService extends Notifier<WindowDropState> {
  static const MethodChannel _channel = MethodChannel('vexumi/window_drop');

  static const Set<String> supportedMediaExtensions = {
    '.mp4',
    '.mov',
    '.mkv',
    '.avi',
    '.webm',
    '.m4v',
    '.png',
    '.jpg',
    '.jpeg',
    '.bmp',
    '.webp',
    '.mp3',
    '.wav',
    '.aac',
    '.flac',
    '.ogg',
    '.m4a',
  };

  static const Set<String> supportedProjectExtensions = {
    '.vxproj',
    '.json',
  };

  static bool isSupportedMediaPath(String path) {
    final ext = p.extension(path).toLowerCase();
    return supportedMediaExtensions.contains(ext);
  }

  static bool isSupportedProjectPath(String path) {
    final ext = p.extension(path).toLowerCase();
    return supportedProjectExtensions.contains(ext);
  }

  static bool isSupportedPath(String path) {
    return isSupportedMediaPath(path) || isSupportedProjectPath(path);
  }

  final List<WindowFilesDroppedCallback> _listeners = [];
  bool _channelBound = false;

  @override
  WindowDropState build() {
    if (!_channelBound) {
      _channelBound = true;
      _channel.setMethodCallHandler(_handleMethodCall);
    }
    return const WindowDropState();
  }

  void addDropListener(WindowFilesDroppedCallback cb) {
    if (!_listeners.contains(cb)) {
      _listeners.add(cb);
    }
  }

  void removeDropListener(WindowFilesDroppedCallback cb) {
    _listeners.remove(cb);
  }

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'dragEnter':
        if (args is Map) {
          final rawPaths = (args['paths'] as List?) ?? const [];
          final paths = rawPaths.map((e) => e.toString()).toList();
          final x = (args['x'] as num?)?.toDouble() ?? 0.0;
          final y = (args['y'] as num?)?.toDouble() ?? 0.0;
          simulateDragEnter(paths, Offset(x, y));
        }
      case 'dragOver':
        if (args is Map) {
          final x = (args['x'] as num?)?.toDouble() ?? 0.0;
          final y = (args['y'] as num?)?.toDouble() ?? 0.0;
          simulateDragOver(Offset(x, y));
        }
      case 'dragLeave':
        simulateDragLeave();
      case 'drop':
        if (args is Map) {
          final rawPaths = (args['paths'] as List?) ?? const [];
          final paths = rawPaths.map((e) => e.toString()).toList();
          final x = (args['x'] as num?)?.toDouble() ?? 0.0;
          final y = (args['y'] as num?)?.toDouble() ?? 0.0;
          await simulateDrop(paths, Offset(x, y));
        }
    }
  }

  void simulateDragEnter(List<String> paths, Offset position) {
    state = WindowDropState(
      isDragging: true,
      hoverPaths: List.unmodifiable(paths),
      position: position,
    );
  }

  void simulateDragOver(Offset position) {
    if (!state.isDragging) return;
    state = state.copyWith(position: position);
  }

  void simulateDragLeave() {
    state = const WindowDropState();
  }

  Future<void> simulateDrop(List<String> paths, Offset position) async {
    state = const WindowDropState();
    if (paths.isEmpty) return;
    final snapshot = List<WindowFilesDroppedCallback>.from(_listeners);
    for (final listener in snapshot) {
      await listener(paths, position);
    }
  }
}

final windowDropProvider =
    NotifierProvider<WindowDropService, WindowDropState>(WindowDropService.new);
