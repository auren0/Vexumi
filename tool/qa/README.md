# Vexumi QA Performance Harness (`tool/qa/`)

Standalone Profile-mode and CLI benchmarking tools running strictly on isolated temporary directories (`SqliteCacheService.init(overrideDirectory: ...)`).

## Guarantees
- **No QA code in `lib/` or Release builds.** Normal Release builds (`flutter build windows --release`) always compile `lib/main.dart` with zero QA instrumentation.
- **User data isolation.** Every run creates a fresh temporary directory under `%TEMP%`, disables autosave, and deletes the temporary directory on exit. User projects, settings, and SQLite databases are never read or modified.
- **Profile build separation.** Profile harnesses build to `build/windows/x64/runner/Profile/vexumi.exe`, separate from `Release/`.

## Prerequisites
- Flutter 3.47.9 at `C:\Users\auren\Documents\Dev\flutter-3.47.9\bin\flutter.bat` (or pass `-FlutterBin`).
- Native engine built in `native/vexumi_engine/build/Release` (`cmake --build native/vexumi_engine/build --config Release`).
- Native dependencies fetched via `scripts/fetch_deps.ps1` (provides FFmpeg/FFprobe for synthetic test media and SSIM/PSNR/VMAF checks).

## 1. UI & Preview Smoothness Benchmarks (9.6.7)

Run all UI/preview benchmarks on a 200-clip 1080p60 project:
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_profile_bench.ps1 -Scenario all -Clips 200
```

Run individual scenarios (`drag200` or `theme_ui`), optionally adding `-Skia`:
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_profile_bench.ps1 -Scenario drag200 -Clips 200
powershell -ExecutionPolicy Bypass -File tool/qa/run_profile_bench.ps1 -Scenario theme_ui -Clips 200 -Skia
```

## 2. Export Speed, Integrity & Quality Benchmarks (9.6.9)

Run all 7 export scenarios (1080p60 & 4K60, short & long, FX/keyframes/PiP/text, 200 clips) with FFprobe verification, CPU/GPU telemetry, and RAM peak tracking:
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_export_bench.ps1 -Encoder auto
```

Run selected scenarios or a specific encoder (`h264_nvenc`, `h264_mf`, `libopenh264`), and optionally compare SSIM/PSNR against a reference MP4 directory (e.g. exported from `stage-9.6.7-complete`):
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_export_bench.ps1 -Scenarios "1080p60_short_fx,4k60_short_fx" -Encoder h264_nvenc -ReferenceDir C:\path\to\ref_967
```

## 3. Startup & RAM Lifecycle Diagnostics (9.6.9)

Run both startup (cold/warm, 0 & 20 projects, phase breakdown) and full RAM lifecycle (launch, 200-clip 1080p60, playback 1080p/4K, in-app export, project close retention, 3× open/close leak check):
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_app_diag.ps1 -Mode all
```

Or run a single mode (`-Mode startup` or `-Mode ram`):
```powershell
powershell -ExecutionPolicy Bypass -File tool/qa/run_app_diag.ps1 -Mode startup
powershell -ExecutionPolicy Bypass -File tool/qa/run_app_diag.ps1 -Mode ram
```
