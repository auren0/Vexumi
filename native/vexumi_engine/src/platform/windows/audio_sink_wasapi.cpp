#include "platform/windows/audio_sink_wasapi.hpp"

#if defined(_WIN32)
#include <audioclient.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstring>

using Microsoft::WRL::ComPtr;

namespace vexumi {

AudioSinkWasapi::~AudioSinkWasapi() { stop(); }

bool AudioSinkWasapi::start(PullSamplesFn pull_cb) {
  stop();
  pull_cb_ = std::move(pull_cb);
  stop_requested_.store(false);
  frames_written_.store(0);
  running_.store(true);
  worker_ = std::thread(&AudioSinkWasapi::thread_main, this);
  return true;
}

void AudioSinkWasapi::stop() {
  stop_requested_.store(true);
  if (worker_.joinable()) {
    worker_.join();
  }
  running_.store(false);
}

void AudioSinkWasapi::thread_main() {
  HRESULT co_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  const bool should_uninit = SUCCEEDED(co_hr);

  DWORD task_idx = 0;
  HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_idx);

  ComPtr<IMMDeviceEnumerator> enumerator;
  ComPtr<IMMDevice> device;
  ComPtr<IAudioClient> client;
  ComPtr<IAudioRenderClient> render_client;
  HANDLE audio_event = nullptr;

  auto cleanup = [&]() {
    if (client) client->Stop();
    if (audio_event) CloseHandle(audio_event);
    if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
    if (should_uninit) CoUninitialize();
    running_.store(false);
  };

  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                              CLSCTX_ALL, IID_PPV_ARGS(&enumerator)))) {
    cleanup();
    return;
  }
  if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
    cleanup();
    return;
  }
  if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                              reinterpret_cast<void**>(client.GetAddressOf())))) {
    cleanup();
    return;
  }

  WAVEFORMATEXTENSIBLE wfx{};
  wfx.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
  wfx.Format.nChannels = 2;
  wfx.Format.nSamplesPerSec = 48000;
  wfx.Format.wBitsPerSample = 32;
  wfx.Format.nBlockAlign = 8;
  wfx.Format.nAvgBytesPerSec = 48000 * 8;
  wfx.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX);
  wfx.Samples.wValidBitsPerSample = 32;
  wfx.dwChannelMask = SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT;
  wfx.SubFormat = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;

  const REFERENCE_TIME buf_duration = 400000;  // 40ms in 100-ns units
  DWORD stream_flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK |
                       AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                       AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
  if (FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, stream_flags,
                                buf_duration, 0, &wfx.Format, nullptr))) {
    cleanup();
    return;
  }

  audio_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (!audio_event || FAILED(client->SetEventHandle(audio_event))) {
    cleanup();
    return;
  }

  UINT32 buffer_frames = 0;
  if (FAILED(client->GetBufferSize(&buffer_frames)) ||
      FAILED(client->GetService(IID_PPV_ARGS(&render_client)))) {
    cleanup();
    return;
  }

  // Pre-fill silence before Start
  BYTE* data = nullptr;
  if (SUCCEEDED(render_client->GetBuffer(buffer_frames, &data))) {
    std::memset(data, 0, static_cast<size_t>(buffer_frames) * 8);
    render_client->ReleaseBuffer(buffer_frames, AUDCLNT_BUFFERFLAGS_SILENT);
  }

  if (FAILED(client->Start())) {
    cleanup();
    return;
  }

  while (!stop_requested_.load()) {
    DWORD wait_res = WaitForSingleObject(audio_event, 50);
    if (stop_requested_.load()) break;
    if (wait_res != WAIT_OBJECT_0 && wait_res != WAIT_TIMEOUT) break;

    UINT32 padding = 0;
    if (FAILED(client->GetCurrentPadding(&padding))) break;
    UINT32 available = (buffer_frames > padding) ? (buffer_frames - padding) : 0;
    if (available == 0) continue;

    BYTE* out_ptr = nullptr;
    if (SUCCEEDED(render_client->GetBuffer(available, &out_ptr)) && out_ptr) {
      if (pull_cb_) {
        pull_cb_(reinterpret_cast<float*>(out_ptr), static_cast<int32_t>(available));
      } else {
        std::memset(out_ptr, 0, static_cast<size_t>(available) * 8);
      }
      render_client->ReleaseBuffer(available, 0);
      frames_written_.fetch_add(available);
    }
  }

  cleanup();
}

}  // namespace vexumi
#endif
