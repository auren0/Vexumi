cmake_minimum_required(VERSION 3.16)
project(vexumi_engine LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(VEXUMI_THIRD_PARTY_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../third_party")

# Discover FFmpeg LGPL SDK
if(NOT DEFINED FFMPEG_ROOT OR NOT EXISTS "${FFMPEG_ROOT}/include/libavformat/avformat.h")
  file(GLOB FFMPEG_CANDIDATES "${VEXUMI_THIRD_PARTY_DIR}/ffmpeg/ffmpeg-*")
  foreach(CAND ${FFMPEG_CANDIDATES})
    if(EXISTS "${CAND}/include/libavformat/avformat.h")
      set(FFMPEG_ROOT "${CAND}" CACHE PATH "FFmpeg root directory" FORCE)
      break()
    endif()
  endforeach()
endif()

if(NOT DEFINED FFMPEG_ROOT OR NOT EXISTS "${FFMPEG_ROOT}/include/libavformat/avformat.h")
  message(FATAL_ERROR "FFmpeg LGPL SDK not found in ${VEXUMI_THIRD_PARTY_DIR}/ffmpeg. Run scripts/fetch_deps.ps1.")
endif()

set(VEXUMI_ENGINE_SOURCES
  src/core/timeline_model.cpp
  src/core/media_probe.cpp
  src/core/media_decoder.cpp
  src/core/compositor_cpu.cpp
  src/core/audio_mixer.cpp
  src/core/thumbnail_waveform.cpp
  src/core/scene_analyzer.cpp
  src/core/proxy_generator.cpp
  src/core/exporter.cpp
  src/core/engine.cpp
)

if(WIN32)
  list(APPEND VEXUMI_ENGINE_SOURCES
    src/platform/windows/text_renderer_win.cpp
    src/platform/windows/gpu_compositor_d3d11.cpp
    src/platform/windows/audio_sink_wasapi.cpp
  )
endif()

add_library(vexumi_engine SHARED ${VEXUMI_ENGINE_SOURCES})
target_compile_definitions(vexumi_engine PRIVATE VEXUMI_ENGINE_EXPORTS NOMINMAX WIN32_LEAN_AND_MEAN _CRT_SECURE_NO_WARNINGS)
target_include_directories(vexumi_engine
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include"
  PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/core"
    "${VEXUMI_THIRD_PARTY_DIR}"
    "${FFMPEG_ROOT}/include"
)

if(MSVC)
  target_compile_options(vexumi_engine PRIVATE /W3 /EHsc /utf-8)
else()
  target_compile_options(vexumi_engine PRIVATE -Wall -Wextra)
endif()

set(FFMPEG_LIBS
  "${FFMPEG_ROOT}/lib/avformat.lib"
  "${FFMPEG_ROOT}/lib/avcodec.lib"
  "${FFMPEG_ROOT}/lib/avfilter.lib"
  "${FFMPEG_ROOT}/lib/avutil.lib"
  "${FFMPEG_ROOT}/lib/swscale.lib"
  "${FFMPEG_ROOT}/lib/swresample.lib"
)
target_link_libraries(vexumi_engine PRIVATE ${FFMPEG_LIBS})

if(WIN32)
  target_link_libraries(vexumi_engine PRIVATE
    d3d11
    dxgi
    d3dcompiler
    d2d1
    dwrite
    windowscodecs
    ole32
    avrt
    uuid
  )
endif()

# Collect FFmpeg runtime DLLs for bundling alongside executable/DLL
file(GLOB FFMPEG_RUNTIME_DLLS "${FFMPEG_ROOT}/bin/*.dll")
if(NOT CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  set(VEXUMI_RUNTIME_DLLS ${FFMPEG_RUNTIME_DLLS} PARENT_SCOPE)
endif()

add_custom_command(TARGET vexumi_engine POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    ${FFMPEG_RUNTIME_DLLS}
    "$<TARGET_FILE_DIR:vexumi_engine>"
  COMMENT "Copying FFmpeg LGPL runtime DLLs"
)

# Standalone C++ test suite
set(VEXUMI_TEST_SOURCES
  tests/engine_tests.cpp
  tests/keyframe_curve_tests.cpp
  src/core/audio_mixer.cpp
  src/core/compositor_cpu.cpp
  src/core/media_decoder.cpp
  src/core/timeline_model.cpp
)
if(WIN32)
  list(APPEND VEXUMI_TEST_SOURCES
    src/platform/windows/gpu_compositor_d3d11.cpp
    src/platform/windows/text_renderer_win.cpp
  )
endif()
add_executable(vexumi_engine_tests ${VEXUMI_TEST_SOURCES})
target_link_libraries(vexumi_engine_tests PRIVATE vexumi_engine ${FFMPEG_LIBS})
if(WIN32)
  target_link_libraries(vexumi_engine_tests PRIVATE
    d3d11 dxgi d3dcompiler d2d1 dwrite windowscodecs ole32 uuid
  )
endif()
target_include_directories(vexumi_engine_tests PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${CMAKE_CURRENT_SOURCE_DIR}/src"
  "${VEXUMI_THIRD_PARTY_DIR}"
  "${FFMPEG_ROOT}/include"
)
target_compile_definitions(vexumi_engine_tests PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN
  VEXUMI_KEYFRAME_FIXTURE_PATH="${CMAKE_CURRENT_SOURCE_DIR}/../../test/fixtures/keyframe_curves_v1.json")
if(MSVC)
  target_compile_options(vexumi_engine_tests PRIVATE /W3 /EHsc /utf-8)
endif()
add_custom_command(TARGET vexumi_engine_tests POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
    $<TARGET_FILE:vexumi_engine>
    ${FFMPEG_RUNTIME_DLLS}
    "$<TARGET_FILE_DIR:vexumi_engine_tests>"
)
