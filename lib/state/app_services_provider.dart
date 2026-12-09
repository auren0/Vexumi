import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/project_repository.dart';
import '../data/sqlite_cache_service.dart';
import '../native/engine_controller.dart';

final sqliteCacheProvider = Provider<SqliteCacheService>((ref) {
  final service = SqliteCacheService();
  ref.onDispose(service.dispose);
  return service;
});

final projectRepositoryProvider = Provider<ProjectRepository>((ref) {
  return ProjectRepository(ref.watch(sqliteCacheProvider));
});

final engineControllerProvider = Provider<EngineController>((ref) {
  final controller = EngineController(
    initialWidth: 1280,
    initialHeight: 720,
    cacheBudgetMb: 256,
  );
  ref.onDispose(controller.dispose);
  return controller;
});
