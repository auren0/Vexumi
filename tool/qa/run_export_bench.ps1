param(
  [string]$Scenarios = '1080p60_short_clean,1080p60_short_fx,1080p60_long_fx,1080p60_200clips,4k60_short_clean,4k60_short_fx,4k60_long_fx',
  [string]$Encoder = 'auto',
  [string]$DllPath = '',
  [string]$DartBin = 'C:\Users\auren\Documents\Dev\flutter-3.47.9\bin\cache\dart-sdk\bin\dart.exe',
  [string]$ReferenceDir = '',
  [string]$KeepOutputsDir = '',
  [string]$StageProfileDir = ''
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
Set-Location $RepoRoot

if (-not $DllPath) {
  $DllPath = Join-Path $RepoRoot 'native\vexumi_engine\build\Release\vexumi_engine.dll'
}
if (-not (Test-Path $DllPath)) {
  throw "vexumi_engine.dll not found at $DllPath"
}

$FfmpegBinDir = (Get-ChildItem -Path (Join-Path $RepoRoot 'native\third_party') -Recurse -Filter 'ffmpeg.exe' | Select-Object -First 1).DirectoryName
$Ffmpeg = Join-Path $FfmpegBinDir 'ffmpeg.exe'
$Ffprobe = Join-Path $FfmpegBinDir 'ffprobe.exe'
$HasNvidiaSmi = $null -ne (Get-Command nvidia-smi -ErrorAction SilentlyContinue)

# Ensure FFmpeg DLLs are on PATH for standalone vexumi_engine.dll loading
$OldPath = $env:PATH
$env:PATH = "$FfmpegBinDir;$(Split-Path $DllPath);$env:PATH"

$QaTemp = if ($KeepOutputsDir) {
  New-Item -ItemType Directory -Path $KeepOutputsDir -Force | Out-Null
  $KeepOutputsDir
} else {
  $d = Join-Path ([System.IO.Path]::GetTempPath()) "vexumi_qa_export_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
  New-Item -ItemType Directory -Path $d -Force | Out-Null
  $d
}

$Src1080 = Join-Path $QaTemp 'src_1080p60.mp4'
$Src4k = Join-Path $QaTemp 'src_4k60.mp4'

try {
  if (-not (Test-Path $Src1080)) {
    Write-Host "Generating synthetic 1080p60 (10s) source..."
    & $Ffmpeg -y -hide_banner -loglevel error `
      -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=10" `
      -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=10,aformat=channel_layouts=stereo" `
      -c:v h264_nvenc -preset p4 -b:v 12M -pix_fmt nv12 -g 120 -c:a aac -b:a 192k $Src1080
    if ($LASTEXITCODE -ne 0) {
      & $Ffmpeg -y -hide_banner -loglevel error `
        -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=10" `
        -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=10,aformat=channel_layouts=stereo" `
        -c:v h264_mf -b:v 12M -pix_fmt nv12 -g 120 -c:a aac -b:a 192k $Src1080
    }
  }
  if (-not (Test-Path $Src4k)) {
    Write-Host "Generating synthetic 4K60 (10s) source..."
    & $Ffmpeg -y -hide_banner -loglevel error `
      -f lavfi -i "testsrc2=size=3840x2160:rate=60:duration=10" `
      -f lavfi -i "sine=frequency=660:sample_rate=48000:duration=10,aformat=channel_layouts=stereo" `
      -c:v h264_nvenc -preset p4 -b:v 30M -pix_fmt nv12 -g 120 -c:a aac -b:a 192k $Src4k
    if ($LASTEXITCODE -ne 0) {
      & $Ffmpeg -y -hide_banner -loglevel error `
        -f lavfi -i "testsrc2=size=3840x2160:rate=60:duration=10" `
        -f lavfi -i "sine=frequency=660:sample_rate=48000:duration=10,aformat=channel_layouts=stereo" `
        -c:v h264_mf -b:v 30M -pix_fmt nv12 -g 120 -c:a aac -b:a 192k $Src4k
    }
  }

  $LogicalCpus = [int]$env:NUMBER_OF_PROCESSORS
  if ($LogicalCpus -le 0) { $LogicalCpus = 1 }
  $BenchDill = Join-Path $QaTemp 'export_bench.dill'
  & $DartBin compile kernel tool/qa/export_bench.dart -o $BenchDill 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to compile export_bench.dart" }

  $ScenarioList = $Scenarios.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }
  $AllResults = @()

  foreach ($sc in $ScenarioList) {
    Write-Host "`n--- Running export scenario: $sc (encoder=$Encoder) ---"
    $resJson = Join-Path $QaTemp "res_${sc}_${Encoder}.json"
    $stageJson = if ($StageProfileDir) {
      New-Item -ItemType Directory -Path $StageProfileDir -Force | Out-Null
      Join-Path $StageProfileDir "stages_${sc}_${Encoder}.json"
    } else { '' }
    if ($stageJson) { $env:VEXUMI_QA_EXPORT_STAGE_JSON = $stageJson } else { Remove-Item Env:VEXUMI_QA_EXPORT_STAGE_JSON -ErrorAction SilentlyContinue }

    $dartArgs = @(
      $BenchDill,
      "--dll=$DllPath",
      "--src1080=$Src1080",
      "--src4k=$Src4k",
      "--out-dir=$QaTemp",
      "--scenario=$sc",
      "--encoder=$Encoder",
      "--out-json=$resJson"
    )
    $proc = Start-Process -FilePath $DartBin -ArgumentList $dartArgs -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $QaTemp "stdout_${sc}.txt") -RedirectStandardError (Join-Path $QaTemp "stderr_${sc}.txt")
    # PowerShell 5.1 requires caching .Handle before exit so .ExitCode is populated.
    $null = $proc.Handle

    $cpuSamples = New-Object System.Collections.Generic.List[double]
    $gpu3dSamples = New-Object System.Collections.Generic.List[double]
    $gpuEncSamples = New-Object System.Collections.Generic.List[double]
    $gpuDecSamples = New-Object System.Collections.Generic.List[double]
    $vramSamples = New-Object System.Collections.Generic.List[double]

    $prevCpu = -1.0
    $prevWall = [DateTime]::UtcNow
    while (-not $proc.HasExited) {
      Start-Sleep -Milliseconds 250
      try {
        $proc.Refresh()
        $now = [DateTime]::UtcNow
        $curCpu = $proc.TotalProcessorTime.TotalSeconds
        $dt = ($now - $prevWall).TotalSeconds
        if ($dt -gt 0.05 -and $prevCpu -ge 0.0) {
          $pct = (($curCpu - $prevCpu) / ($dt * $LogicalCpus)) * 100.0
          if ($pct -ge 0 -and $pct -le 105.0) { $cpuSamples.Add([math]::Round($pct, 1)) }
        }
        $prevCpu = $curCpu
        $prevWall = $now
      } catch {}
      if ($HasNvidiaSmi) {
        try {
          $smi = & nvidia-smi --query-gpu=utilization.gpu,utilization.encoder,utilization.decoder,memory.used --format=csv,noheader,nounits 2>$null
          if ($smi) {
            $parts = $smi.Split(',')
            if ($parts.Count -ge 4) {
              $gpu3dSamples.Add([double]$parts[0].Trim())
              $gpuEncSamples.Add([double]$parts[1].Trim())
              $gpuDecSamples.Add([double]$parts[2].Trim())
              $vramSamples.Add([double]$parts[3].Trim())
            }
          }
        } catch {}
      }
    }
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
      Write-Warning "Scenario $sc exited with code $($proc.ExitCode)"
      Get-Content (Join-Path $QaTemp "stderr_${sc}.txt") -ErrorAction SilentlyContinue
      continue
    }

    $r = Get-Content $resJson -Raw | ConvertFrom-Json

    # FFprobe verification (frame count, video duration, audio duration, sync delta)
    $probeRaw = & $Ffprobe -v error -count_frames -show_entries stream=codec_type,codec_name,width,height,nb_read_frames,duration,bit_rate,r_frame_rate -show_entries format=duration,bit_rate -of json $r.outputPath
    $probe = $probeRaw | ConvertFrom-Json
    $vStream = $probe.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1
    $aStream = $probe.streams | Where-Object { $_.codec_type -eq 'audio' } | Select-Object -First 1

    $vFrames = if ($vStream) { [int]$vStream.nb_read_frames } else { 0 }
    $vDur = if ($vStream) { [double]$vStream.duration } else { 0.0 }
    $aDur = if ($aStream) { [double]$aStream.duration } else { 0.0 }
    $avDeltaMs = [math]::Round(($vDur - $aDur) * 1000.0, 2)

    $avg = { param($list) if ($list.Count -eq 0) { 0.0 } else { [math]::Round(($list | Measure-Object -Average).Average, 1) } }
    $max = { param($list) if ($list.Count -eq 0) { 0.0 } else { [math]::Round(($list | Measure-Object -Maximum).Maximum, 1) } }

    $entry = [ordered]@{
      scenario = $r.scenario
      encoder = $r.selectedEncoder
      resolution = "$($r.width)x$($r.height)"
      wallMs = $r.wallMs
      exportFps = $r.exportFps
      realtimeX = $r.realtimeRatio
      expectedFrames = $r.totalFrames
      probedFrames = $vFrames
      vDurSec = [math]::Round($vDur, 4)
      aDurSec = [math]::Round($aDur, 4)
      avDeltaMs = $avDeltaMs
      sizeMb = [math]::Round($r.outputBytes / 1MB, 2)
      peakWsMb = $r.memPeakWsMb
      peakPrivMb = $r.memPeakPrivMb
      cpuAvgPct = if ($r.procCpuAvgAllCoresPct) { $r.procCpuAvgAllCoresPct } else { (& $avg $cpuSamples) }
      cpuSingleCorePct = if ($r.procCpuAvgSingleCorePct) { $r.procCpuAvgSingleCorePct } else { 0.0 }
      cpuMaxPct = (& $max $cpuSamples)
      gpu3dAvgPct = (& $avg $gpu3dSamples)
      gpuEncAvgPct = (& $avg $gpuEncSamples)
      gpuEncMaxPct = (& $max $gpuEncSamples)
      gpuDecAvgPct = (& $avg $gpuDecSamples)
      vramMaxMiB = (& $max $vramSamples)
    }

    if ($stageJson -and (Test-Path $stageJson)) {
      $entry['stages'] = (Get-Content $stageJson -Raw | ConvertFrom-Json)
    }

    # Optional quality verification vs reference MP4
    if ($ReferenceDir) {
      $refFile = Join-Path $ReferenceDir (Split-Path $r.outputPath -Leaf)
      if (Test-Path $refFile) {
        $qOut = & $Ffmpeg -hide_banner -i $r.outputPath -i $refFile -lavfi "[0:v][1:v]ssim;[0:v][1:v]psnr" -f null - 2>&1 | Out-String
        $ssimM = [regex]::Match($qOut, 'All:([0-9.]+)')
        $psnrM = [regex]::Match($qOut, 'average:([0-9.inf]+)')
        $entry['ssimVsRef'] = if ($ssimM.Success) { $ssimM.Groups[1].Value } else { 'n/a' }
        $entry['psnrVsRef'] = if ($psnrM.Success) { $psnrM.Groups[1].Value } else { 'n/a' }
      }
    }

    $AllResults += $entry
    Write-Host ("  => {0} | {1} | {2} ms ({3} fps, {4}x RT) | frames {5}/{6} | AV delta {7} ms | CPU avg {8}% | GPU 3D {9}% / Enc {10}% | Peak Priv {11} MB" -f `
      $entry.scenario, $entry.encoder, $entry.wallMs, $entry.exportFps, $entry.realtimeX, $entry.probedFrames, $entry.expectedFrames, $entry.avDeltaMs, $entry.cpuAvgPct, $entry.gpu3dAvgPct, $entry.gpuEncAvgPct, $entry.peakPrivMb)
  }

  Write-Host "`n=== EXPORT BENCHMARK SUMMARY JSON ==="
  $AllResults | ConvertTo-Json -Depth 6
} finally {
  Remove-Item Env:VEXUMI_QA_EXPORT_STAGE_JSON -ErrorAction SilentlyContinue
  $env:PATH = $OldPath
  if (-not $KeepOutputsDir) {
    Remove-Item -Path $QaTemp -Recurse -Force -ErrorAction SilentlyContinue
  }
}
