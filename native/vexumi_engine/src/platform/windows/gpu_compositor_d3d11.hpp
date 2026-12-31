#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <vector>

#include "core/compositor.hpp"

#if defined(_WIN32)
#include <d3d11.h>
#include <d3d11_4.h>
#include <dxgi.h>
#include <wrl/client.h>
#endif

namespace vexumi {

#if defined(_WIN32)
class GpuCompositorD3D11 {
 public:
  static constexpr int kTargetCount = 4;

  GpuCompositorD3D11() = default;
  ~GpuCompositorD3D11();

  bool init(IDXGIAdapter* adapter, int32_t width, int32_t height);
  bool resize(int32_t width, int32_t height);
  void shutdown();

  bool is_ready() const {
    std::lock_guard<std::mutex> lock(state_mu_);
    return ready_;
  }
  int32_t width() const {
    std::lock_guard<std::mutex> lock(state_mu_);
    return width_;
  }
  int32_t height() const {
    std::lock_guard<std::mutex> lock(state_mu_);
    return height_;
  }
  bool using_fence_sync() const {
    std::lock_guard<std::mutex> lock(state_mu_);
    return using_fence_sync_;
  }

  bool composite_layers(const std::vector<ResolvedLayer>& layers,
                        int32_t target_width,
                        int32_t target_height,
                        const std::function<bool()>& is_stale = nullptr,
                        bool* out_resized = nullptr,
                        uint32_t background_argb = 0xFF000000,
                        const std::function<void()>& wait_until_present = nullptr);

  bool render_frame(const TimelineSnapshot& snapshot,
                    int64_t time_us,
                    MediaDecoderPool& decoder_pool,
                    FrameCache* frame_cache,
                    TextRenderer& text_renderer,
                    const std::function<bool()>& is_stale = nullptr);

  // Acquires the current front surface handle and a release callback/context
  // that tracks reader lifetime and releases the underlying D3D11 texture.
  bool acquire_front_surface(HANDLE* out_handle,
                             void (**out_release_cb)(void*),
                             void** out_release_ctx,
                             int32_t* out_w,
                             int32_t* out_h);

 private:
  struct RenderTargetSlot {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv;
    HANDLE shared_handle = nullptr;
    std::shared_ptr<std::atomic<int32_t>> active_readers;
    uint64_t last_used_seq = 0;
  };

  bool allocate_targets(int32_t width,
                        int32_t height,
                        RenderTargetSlot out_targets[kTargetCount]);
  bool create_sync_objects();
  bool signal_and_wait_gpu();
  bool ensure_upload_texture(int32_t w, int32_t h);
  bool compile_shaders();
  int select_back_target_locked() const;

  // Lock order: render_mu_ -> state_mu_. acquire_front_surface locks only state_mu_.
  std::mutex render_mu_;
  mutable std::mutex state_mu_;

  bool ready_ = false;
  bool using_fence_sync_ = false;
  bool has_valid_frame_ = false;
  int32_t width_ = 0;
  int32_t height_ = 0;
  int front_index_ = 0;
  int last_acquired_index_ = -1;
  uint64_t use_seq_ = 0;

  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> ctx_;
  Microsoft::WRL::ComPtr<ID3D11Device5> device5_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext4> ctx4_;
  Microsoft::WRL::ComPtr<ID3D11Fence> fence_;
  HANDLE fence_event_ = nullptr;
  uint64_t fence_value_ = 0;
  Microsoft::WRL::ComPtr<ID3D11Query> event_query_;

  Microsoft::WRL::ComPtr<ID3D11VertexShader> vs_;
  Microsoft::WRL::ComPtr<ID3D11PixelShader> ps_;
  Microsoft::WRL::ComPtr<ID3D11InputLayout> input_layout_;
  Microsoft::WRL::ComPtr<ID3D11Buffer> vb_;
  Microsoft::WRL::ComPtr<ID3D11Buffer> cb_;
  Microsoft::WRL::ComPtr<ID3D11SamplerState> sampler_;
  Microsoft::WRL::ComPtr<ID3D11BlendState> alpha_blend_;

  // Reusable dynamic upload texture for decoded BGRA layer frames
  int32_t upload_w_ = 0;
  int32_t upload_h_ = 0;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> upload_tex_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> upload_srv_;

  RenderTargetSlot targets_[kTargetCount];
};
#endif

}  // namespace vexumi
