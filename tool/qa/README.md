# Vexumi QA Performance Harness (`tool/qa/`)

Standalone Profile-mode benchmarking tools using Flutter `FrameTiming` on an isolated temporary profile (`SqliteCacheService.init(overrideDirectory: ...)`).

## Guarantees
- **No QA code in `lib/` or Release builds.** Normal Release builds (`flutter build windows --release`) always compile `lib/main.dart` with zero QA instrumentation.
- **User data isolation.** Every run creates a fresh temporary directory under `%TEMP%`, disables autosave, and deletes the temporary directory on exit. User projects, settings, and SQLite databases are never read or modified.
- **Profile build separation.** Builds go to `build/windows/x64/runner/Profile/vexumi.exe`, separate from `Release/`.

## Prerequisites
- Flutter 3.47.9 at `C:\Users\auren\Documents\Dev\flutter-3.47.9\bin\flutter.bat` (or pass `-FlutterBin`).
- Native dependencies fetched via `scripts/fetch_deps.ps1` (provides FFmpeg for synthetic 1080p60 test video).

## Usage

Run all UI/preview benchmarks on a 200-clip 1080p60 project:
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_profile_bench.ps1 -Scenario all -Clips 200
```

Run only the 9.6.7.4 preview text-drag benchmark (4 s, 250 Hz synthetic pointer):
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_profile_bench.ps1 -Scenario drag200 -Clips 200
```

Run only the 9.6.7.5 UI benchmark (first settings open, 8 theme switches closed/open, 4 s playback vsync + transport button stability):
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_profile_bench.ps1 -Scenario theme_ui -Clips 200
```

Add `-Skia` to measure with Impeller disabled (`FLUTTER_ENGINE_SWITCH_1=enable-impeller=false`).
