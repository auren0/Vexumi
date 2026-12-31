param(
  [ValidateSet('startup', 'ram', 'all')]
  [string]$Mode = 'all',
  [string]$FlutterBin = 'C:\Users\auren\Documents\Dev\flutter-3.47.9\bin\flutter.bat',
  [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
Set-Location $RepoRoot

$QaTemp = Join-Path ([System.IO.Path]::GetTempPath()) "vexumi_qa_app_diag_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
New-Item -ItemType Directory -Path $QaTemp -Force | Out-Null

$Ffmpeg = (Get-ChildItem -Path (Join-Path $RepoRoot 'native\third_party') -Recurse -Filter 'ffmpeg.exe' | Select-Object -First 1).FullName

try {
  if (-not $SkipBuild) {
    Write-Host "Building Profile app diagnostics harness..."
    & $FlutterBin build windows --profile -t tool/qa/app_diag_main.dart 2>&1 | Select-Object -Last 10
    if ($LASTEXITCODE -ne 0) {
      throw "Profile build failed with exit code $LASTEXITCODE"
    }
  }

  $Exe = Join-Path $RepoRoot 'build\windows\x64\runner\Profile\vexumi.exe'
  if (-not (Test-Path $Exe)) {
    throw "Profile executable not found: $Exe"
  }

  $Summary = [ordered]@{}

  if ($Mode -eq 'startup' -or $Mode -eq 'all') {
    # 1. Cold-ish first launch (0 projects) + 3 warm launches (0 projects)
    $startup0Runs = @()
    $prof0 = Join-Path $QaTemp 'prof_0'
    for ($i = 0; $i -lt 4; $i++) {
      $out = Join-Path $QaTemp "startup_0_$i.json"
      $epochUs = [int64](([DateTime]::UtcNow - ([DateTime]::SpecifyKind([DateTime]'1970-01-01T00:00:00', 'Utc'))).TotalMilliseconds * 1000.0)
      $p = Start-Process -FilePath $Exe -ArgumentList @("--mode=startup", "--launch-us=$epochUs", "--profile-dir=$prof0", "--out=$out") -NoNewWindow -Wait -PassThru
      if ($p.ExitCode -eq 0 -and (Test-Path $out)) {
        $startup0Runs += (Get-Content $out -Raw | ConvertFrom-Json)
      }
      Start-Sleep -Milliseconds 300
    }
    $Summary['startup_0_projects'] = $startup0Runs

    # 2. Startup with 20 existing .vxproj files (warm DB vs fresh)
    $startup20Runs = @()
    $prof20 = Join-Path $QaTemp 'prof_20'
    for ($i = 0; $i -lt 3; $i++) {
      $out = Join-Path $QaTemp "startup_20_$i.json"
      $seedArg = if ($i -eq 0) { "--seed-projects=20" } else { "--seed-projects=0" }
      $epochUs = [int64](([DateTime]::UtcNow - ([DateTime]::SpecifyKind([DateTime]'1970-01-01T00:00:00', 'Utc'))).TotalMilliseconds * 1000.0)
      $p = Start-Process -FilePath $Exe -ArgumentList @("--mode=startup", "--launch-us=$epochUs", "--profile-dir=$prof20", $seedArg, "--out=$out") -NoNewWindow -Wait -PassThru
      if ($p.ExitCode -eq 0 -and (Test-Path $out)) {
        $startup20Runs += (Get-Content $out -Raw | ConvertFrom-Json)
      }
      Start-Sleep -Milliseconds 300
    }
    $Summary['startup_20_projects'] = $startup20Runs

    # 3. Phase-by-phase breakdown (0 projects and 20 projects)
    foreach ($seed in @(0, 20)) {
      $out = Join-Path $QaTemp "phases_${seed}.json"
      $profP = Join-Path $QaTemp "prof_phases_${seed}"
      $epochUs = [int64](([DateTime]::UtcNow - ([DateTime]::SpecifyKind([DateTime]'1970-01-01T00:00:00', 'Utc'))).TotalMilliseconds * 1000.0)
      $p = Start-Process -FilePath $Exe -ArgumentList @("--mode=startup_phases", "--launch-us=$epochUs", "--profile-dir=$profP", "--seed-projects=$seed", "--out=$out") -NoNewWindow -Wait -PassThru
      if ($p.ExitCode -eq 0 -and (Test-Path $out)) {
        $Summary["startup_phases_${seed}_projects"] = (Get-Content $out -Raw | ConvertFrom-Json)
      }
    }
  }

  if ($Mode -eq 'ram' -or $Mode -eq 'all') {
    $Src1080 = Join-Path $QaTemp 'ram_1080p60.mp4'
    $Src4k = Join-Path $QaTemp 'ram_4k60.mp4'
    Write-Host "Generating synthetic 1080p60 and 4K60 media for RAM suite..."
    & $Ffmpeg -y -hide_banner -loglevel error `
      -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=10" `
      -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=10,aformat=channel_layouts=stereo" `
      -c:v h264_nvenc -preset p4 -b:v 12M -pix_fmt nv12 -g 120 -c:a aac -b:a 192k $Src1080
    & $Ffmpeg -y -hide_banner -loglevel error `
      -f lavfi -i "testsrc2=size=3840x2160:rate=60:duration=10" `
      -f lavfi -i "sine=frequency=660:sample_rate=48000:duration=10,aformat=channel_layouts=stereo" `
      -c:v h264_nvenc -preset p4 -b:v 30M -pix_fmt nv12 -g 120 -c:a aac -b:a 192k $Src4k

    $outRam = Join-Path $QaTemp 'ram_results.json'
    $profRam = Join-Path $QaTemp 'prof_ram'
    Write-Host "Running full RAM lifecycle suite..."
    $p = Start-Process -FilePath $Exe -ArgumentList @("--mode=ram", "--profile-dir=$profRam", "--src1080=$Src1080", "--src4k=$Src4k", "--out=$outRam") -NoNewWindow -Wait -PassThru
    if ($p.ExitCode -ne 0) {
      throw "RAM suite exited with code $($p.ExitCode)"
    }
    $Summary['ram'] = (Get-Content $outRam -Raw | ConvertFrom-Json)
  }

  Write-Host "`n=== APP DIAGNOSTICS SUMMARY JSON ==="
  $Summary | ConvertTo-Json -Depth 8
} finally {
  Remove-Item -Path $QaTemp -Recurse -Force -ErrorAction SilentlyContinue
}
