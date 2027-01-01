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
  static constexpr int kExportRingSize = 4;

  GpuCompositorD3D11() = default;
  ~GpuCompositorD3D11();

  bool init(IDXGIAdapter* adapter, int32_t width, int32_t height);
  bool init_offscreen_export(int32_t width, int32_t height);
  bool resize(int32_t width, int32_t height);
  void trim_transient_resources();
  void release_project_resources();
  void shutdown();

  bool is_ready() const {
    std::lock_guard<std::mutex> lock(state_mu_);
    return ready_;
  }
  bool is_export_ready() const {
    std::lock_guard<std::mutex> lock(state_mu_);
    return export_ready_;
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

  // Offscreen export pipeline: composite layers on GPU, convert BGRA->NV12 in
  // HLSL (BT.601 limited range matching libswscale default), and enqueue
  // async CopyResource into staging ring slot [0..kExportRingSize-1].
  bool submit_export_frame_nv12(const std::vector<ResolvedLayer>& layers,
                                uint32_t background_argb,
                                int slot_index,
                                bool* out_device_lost = nullptr);

  // Maps staging ring slot and copies NV12 planes (Y + interleaved UV).
  bool readback_export_slot_nv12(int slot_index,
                                 uint8_t* dst_y,
                                 int32_t dst_y_stride,
                                 uint8_t* dst_uv,
                                 int32_t dst_uv_stride,
                                 bool* out_device_lost = nullptr);

  // Maps staging ring slot and writes YUV420P directly (copies Y, deinterleaves UV).
  bool readback_export_slot_yuv420p(int slot_index,
                                    uint8_t* dst_y,
                                    int32_t dst_y_stride,
                                    uint8_t* dst_u,
                                    int32_t dst_u_stride,
                                    uint8_t* dst_v,
                                    int32_t dst_v_stride,
                                    bool* out_device_lost = nullptr);

  // Uploads a BGRA image and runs the BGRA->NV12 shader directly (for unit tests).
  bool convert_bgra_to_nv12(const uint8_t* bgra,
                            int32_t width,
                            int32_t height,
                            uint8_t* dst_y,
                            int32_t dst_y_stride,
                            uint8_t* dst_uv,
                            int32_t dst_uv_stride);

  // Composites layers offscreen and reads back BGRA (for GPU/CPU parity tests).
  bool composite_export_bgra(const std::vector<ResolvedLayer>& layers,
                             uint32_t background_argb,
                             std::vector<uint8_t>& out_bgra);

  // Acquires the current front surface handle and a release callback/context
  // that tracks reader lifetime and releases the underlying D3D11 texture.
  bool acquire_front_surface(HANDLE* out_handle,
                             void (**out_release_cb)(void*),
                             void** out_release_ctx,
                             int32_t* out_w,
                             int32_t* out_h);

 private:
  static constexpr int kUploadPoolSize = 6;

  struct RenderTargetSlot {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv;
    HANDLE shared_handle = nullptr;
    std::shared_ptr<std::atomic<int32_t>> active_readers;
    uint64_t last_used_seq = 0;
  };

  struct UploadTextureSlot {
    int32_t w = 0;
    int32_t h = 0;
    uint64_t last_use = 0;
    std::weak_ptr<const BgraFrame> cached_frame;
    const uint8_t* cached_pixels = nullptr;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> tex;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> srv;
  };

  struct ExportStagingSlot {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> staging_y;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> staging_uv;
  };

  bool allocate_targets(int32_t width,
                        int32_t height,
                        RenderTargetSlot out_targets[kTargetCount]);
  bool allocate_export_targets(int32_t width, int32_t height);
  bool create_sync_objects();
  bool signal_and_wait_gpu();
  UploadTextureSlot* acquire_upload_texture(
      int32_t w,
      int32_t h,
      const std::shared_ptr<const BgraFrame>& frame,
      bool* out_cache_hit);
  bool ensure_blur_targets(int32_t w, int32_t h);
  bool compile_shaders();
  bool compile_export_shaders();
  bool ensure_blur_shaders();
  int select_back_target_locked() const;
  bool draw_layers_to_rtv(const std::vector<ResolvedLayer>& layers,
                          int32_t target_width,
                          int32_t target_height,
                          ID3D11RenderTargetView* rt_view,
                          uint32_t background_argb,
                          bool exact_box_blur,
                          bool* out_device_lost = nullptr);
  bool run_bgra_to_nv12_passes(ID3D11ShaderResourceView* bgra_srv,
                               int slot_index,
                               bool* out_device_lost = nullptr);
  bool check_device_lost(HRESULT hr, bool* out_device_lost) const;

  // Lock order: render_mu_ -> state_mu_. acquire_front_surface locks only state_mu_.
  std::mutex render_mu_;
  mutable std::mutex state_mu_;

  bool ready_ = false;
  bool export_ready_ = false;
  bool using_fence_sync_ = false;
  bool has_valid_frame_ = false;
  int32_t width_ = 0;
  int32_t height_ = 0;
  int front_index_ = 0;
  int last_acquired_index_ = -1;
  uint64_t use_seq_ = 0;
  uint64_t upload_use_seq_ = 0;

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

  // Offscreen export shaders & constant buffers
  Microsoft::WRL::ComPtr<ID3D11VertexShader> fs_vs_;
  Microsoft::WRL::ComPtr<ID3D11PixelShader> nv12_y_ps_;
  Microsoft::WRL::ComPtr<ID3D11PixelShader> nv12_uv_ps_;
  Microsoft::WRL::ComPtr<ID3D11PixelShader> blur_h_ps_;
  Microsoft::WRL::ComPtr<ID3D11PixelShader> blur_v_ps_;
  Microsoft::WRL::ComPtr<ID3D11Buffer> export_cb_;

  // Offscreen export render targets & staging ring
  Microsoft::WRL::ComPtr<ID3D11Texture2D> export_bgra_tex_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> export_bgra_rtv_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> export_bgra_srv_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> export_y_tex_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> export_y_rtv_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> export_uv_tex_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> export_uv_rtv_;
  ExportStagingSlot export_ring_[kExportRingSize];

  // Lazily allocated blur scratch targets (export exact box blur)
  int32_t blur_w_ = 0;
  int32_t blur_h_ = 0;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> blur_tmp_tex_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> blur_tmp_rtv_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> blur_tmp_srv_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> blur_out_tex_;
  Microsoft::WRL::ComPtr<ID3D11RenderTargetView> blur_out_rtv_;
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> blur_out_srv_;

  // Small LRU pool of dynamic upload textures for mixed-resolution layers
  UploadTextureSlot upload_pool_[kUploadPoolSize];

  RenderTargetSlot targets_[kTargetCount];
};
#endif

}  // namespace vexumi
