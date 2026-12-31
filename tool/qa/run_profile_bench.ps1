param(
  [ValidateSet('drag200', 'theme_ui', 'all')]
  [string]$Scenario = 'all',
  [int]$Clips = 200,
  [string]$FlutterBin = 'C:\Users\auren\Documents\Dev\flutter-3.47.9\bin\flutter.bat',
  [switch]$SkipBuild,
  [switch]$Skia
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
Set-Location $RepoRoot

$QaTemp = Join-Path ([System.IO.Path]::GetTempPath()) "vexumi_qa_bench_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
New-Item -ItemType Directory -Path $QaTemp -Force | Out-Null

$VideoPath = Join-Path $QaTemp 'qa_1080p60.mp4'
$OutJson = Join-Path $QaTemp 'qa_results.json'

# Locate FFmpeg bundled in native/third_party or PATH to generate a synthetic 1080p60 clip.
$Ffmpeg = $null
$Bundled = Get-ChildItem -Path (Join-Path $RepoRoot 'native\third_party') -Recurse -Filter 'ffmpeg.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($Bundled) {
  $Ffmpeg = $Bundled.FullName
} else {
  $Cmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
  if ($Cmd) { $Ffmpeg = $Cmd.Source }
}

if ($Ffmpeg) {
  Write-Host "Generating synthetic 1080p60 MP4..."
  & $Ffmpeg -y -hide_banner -loglevel error `
    -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=6" `
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=6" `
    -c:v h264_mf -pix_fmt nv12 -g 120 -c:a aac -b:a 128k `
    $VideoPath
  if ($LASTEXITCODE -ne 0) {
    & $Ffmpeg -y -hide_banner -loglevel error `
      -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=6" `
      -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=6" `
      -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 120 -c:a aac -b:a 128k `
      $VideoPath
  }
}

$VideoArg = if (Test-Path $VideoPath) { $VideoPath } else { '' }

if (-not $SkipBuild) {
  Write-Host "Building Profile QA harness ($Scenario, $Clips clips)..."
  & $FlutterBin build windows --profile -t tool/qa/perf_bench_main.dart `
    "--dart-define=VEXUMI_QA_SCENARIO=$Scenario" `
    "--dart-define=VEXUMI_QA_VIDEO=$VideoArg" `
    "--dart-define=VEXUMI_QA_OUT=$OutJson" `
    "--dart-define=VEXUMI_QA_CLIPS=$Clips"
  if ($LASTEXITCODE -ne 0) {
    throw "Profile build failed with exit code $LASTEXITCODE"
  }
}

$Exe = Join-Path $RepoRoot 'build\windows\x64\runner\Profile\vexumi.exe'
if (-not (Test-Path $Exe)) {
  throw "Profile executable not found: $Exe"
}

$OldImpeller = $env:FLUTTER_ENGINE_SWITCH_1
if ($Skia) {
  $env:FLUTTER_ENGINE_SWITCH_1 = 'enable-impeller=false'
}
try {
  Write-Host "Running Profile benchmark (isolated temp profile)..."
  $proc = Start-Process -FilePath $Exe -NoNewWindow -Wait -PassThru
  if ($proc.ExitCode -ne 0) {
    throw "Profile benchmark exited with code $($proc.ExitCode)"
  }
} finally {
  if ($Skia) {
    if ($null -eq $OldImpeller) {
      Remove-Item Env:FLUTTER_ENGINE_SWITCH_1 -ErrorAction SilentlyContinue
    } else {
      $env:FLUTTER_ENGINE_SWITCH_1 = $OldImpeller
    }
  }
}

if (Test-Path $OutJson) {
  Write-Host "`n=== QA BENCHMARK RESULTS ==="
  Get-Content $OutJson -Raw
} else {
  throw "Expected QA results JSON was not produced at $OutJson"
}

Remove-Item -Path $QaTemp -Recurse -Force -ErrorAction SilentlyContinue
