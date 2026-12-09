param(
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$ThirdParty = Join-Path $Root "native\third_party"

# 1. FFmpeg LGPL shared SDK (Windows x64)
$FfmpegDir = Join-Path $ThirdParty "ffmpeg\ffmpeg-n8.1-latest-win64-lgpl-shared-8.1"
if ($Force -or -not (Test-Path (Join-Path $FfmpegDir "include\libavformat\avformat.h"))) {
    Write-Host "Downloading FFmpeg n8.1 LGPL shared SDK for Windows x64..."
    $FfmpegParent = Join-Path $ThirdParty "ffmpeg"
    New-Item -ItemType Directory -Force -Path $FfmpegParent | Out-Null
    $ZipPath = Join-Path $FfmpegParent "ffmpeg-win64-lgpl.zip"
    Invoke-WebRequest -Uri "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-lgpl-shared-8.1.zip" -OutFile $ZipPath
    Expand-Archive -Path $ZipPath -DestinationPath $FfmpegParent -Force
    Remove-Item $ZipPath -Force
}

# 2. nlohmann/json single header (MIT)
$JsonHeader = Join-Path $ThirdParty "nlohmann\json.hpp"
if ($Force -or -not (Test-Path $JsonHeader)) {
    Write-Host "Downloading nlohmann/json v3.11.3..."
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $JsonHeader) | Out-Null
    Invoke-WebRequest -Uri "https://github.com/nlohmann/json/releases/download/v3.11.3/json.hpp" -OutFile $JsonHeader
}

Write-Host "All native third-party dependencies are ready."
