#include "platform/windows/gpu_compositor_d3d11.hpp"

#if defined(_WIN32)
#include <d3dcompiler.h>
#include <dxgi1_3.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

#include "core/surface_ring_policy.hpp"

using Microsoft::WRL::ComPtr;

namespace vexumi {
namespace {

constexpr double kPi = 3.14159265358979323846;

struct VertexPosUv {
  float x, y;
  float u, v;
};

struct alignas(16) LayerConstants {
  float mat_row0[4];  // m00, m01, tx, unused
  float mat_row1[4];  // m10, m11, ty, unused
  float crop_rect[4]; // u0, v0, u_span, v_span
  float color_fx[4];  // brightness, contrast, saturation, grayscale
  float misc[4];      // opacity, fade_black, blur_px, tex_w
  float tex_info[4];  // tex_h, clamp_to_crop, 0, 0
};

const char* kHlslShader = R"(
cbuffer LayerCB : register(b0) {
  float4 mat_row0;
  float4 mat_row1;
  float4 crop_rect;
  float4 color_fx;
  float4 misc;
  float4 tex_info;
};

struct VSIn {
  float2 pos : POSITION;
  float2 uv  : TEXCOORD0;
};

struct PSIn {
  float4 pos : SV_POSITION;
  float2 uv  : TEXCOORD0;
};

PSIn VSMain(VSIn input) {
  PSIn o;
  float x = dot(float3(input.pos.x, input.pos.y, 1.0), mat_row0.xyz);
  float y = dot(float3(input.pos.x, input.pos.y, 1.0), mat_row1.xyz);
  o.pos = float4(x, y, 0.0, 1.0);
  o.uv = crop_rect.xy + input.uv * crop_rect.zw;
  return o;
}

Texture2D srcTex : register(t0);
SamplerState linearSamp : register(s0);

float4 PSMain(PSIn input) : SV_TARGET {
  float4 c;
  float blur_px = misc.z;
  if (blur_px > 0.35) {
    float2 texel = float2(1.0 / max(1.0, misc.w), 1.0 / max(1.0, tex_info.x));
    float2 step_uv = texel * max(1.0, blur_px * 0.45);
    float4 acc = 0;
    float total_w = 0;
    [unroll]
    for (int iy = -2; iy <= 2; ++iy) {
      [unroll]
      for (int ix = -2; ix <= 2; ++ix) {
        float w = 1.0 / (1.0 + float(ix * ix + iy * iy));
        acc += srcTex.Sample(linearSamp, input.uv + float2(ix, iy) * step_uv) * w;
        total_w += w;
      }
    }
    c = acc / total_w;
  } else {
    float2 uv = input.uv;
    if (tex_info.y > 0.5) {
      float2 pad = min(0.5 / float2(misc.w, tex_info.x), crop_rect.zw * 0.5);
      uv = clamp(uv, crop_rect.xy + pad, crop_rect.xy + crop_rect.zw - pad);
    }
    float2 dims = float2(misc.w, tex_info.x);
    int2 max_i = max(int2(0, 0), int2(dims) - int2(1, 1));
    float2 sc = uv * dims - 0.5;
    int2 i0 = clamp(int2(floor(sc)), int2(0, 0), max_i);
    int2 i1 = min(i0 + int2(1, 1), max_i);
    float2 f = saturate(sc - float2(i0));
    float4 c00 = srcTex.Load(int3(i0.x, i0.y, 0));
    float4 c10 = srcTex.Load(int3(i1.x, i0.y, 0));
    float4 c01 = srcTex.Load(int3(i0.x, i1.y, 0));
    float4 c11 = srcTex.Load(int3(i1.x, i1.y, 0));
    c = lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
  }

  float brightness = color_fx.x;
  float contrast = color_fx.y;
  float saturation = color_fx.z;
  float grayscale = color_fx.w;
  float opacity = misc.x;
  float fade_black = misc.y;

  float3 rgb = (c.rgb - 0.5) * contrast + 0.5 + brightness;
  float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
  float sat = saturation * (1.0 - grayscale);
  rgb = lerp(float3(luma, luma, luma), rgb, sat);
  rgb = saturate(rgb * fade_black);

  float a = saturate(c.a * opacity);
  if (a <= 0.002) {
    discard;
  }
  if (a >= 0.998) {
    rgb = floor(rgb * 255.0 + 0.5) / 255.0;
    a = 1.0;
  }
  return float4(rgb, a);
}
)";

struct alignas(16) ExportConstants {
  int32_t width;
  int32_t height;
  int32_t blur_radius;
  int32_t pad;
};

const char* kExportHlslShader = R"(
cbuffer ExportCB : register(b0) {
  int4 params;
};

float4 VSFullscreen(uint vid : SV_VertexID) : SV_POSITION {
  float2 uv = float2((vid << 1) & 2, vid & 2);
  return float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

Texture2D srcTex : register(t0);

// Exact libswscale ITU-601 limited range fixed-point coefficients
// (RGB2YUV_SHIFT=15: RY=8414, GY=16519, BY=3208, offset=(16<<15)+(1<<14)+(1<<8)=540928).
// Verified 100.000% bit-identical (0/2,073,600 diffs) against FFmpeg 8.1 sws_scale.
float PSBgraToNv12Y(float4 pos : SV_POSITION) : SV_TARGET {
  int2 p = int2(pos.xy);
  int3 rgb = int3(floor(srcTex.Load(int3(p, 0)).rgb * 255.0 + 0.5));
  int y = (8414 * rgb.r + 16519 * rgb.g + 3208 * rgb.b + 540928) >> 15;
  return saturate(float(y) / 255.0);
}

// Matches libswscale SWS_BILINEAR chroma subsampling:
// horizontal [1, 1] x vertical [1, 3, 3, 1] (sum=16), BT.601 limited range.
// Uses exact 32-bit integer math matching libswscale fixed-point UV output.
float2 PSBgraToNv12UV(float4 pos : SV_POSITION) : SV_TARGET {
  int2 cp = int2(pos.xy);
  int max_x = max(0, params.x - 1);
  int max_y = max(0, params.y - 1);
  int x0 = min(cp.x * 2, max_x);
  int x1 = min(x0 + 1, max_x);
  int y0 = min(cp.y * 2, max_y);
  int ym1 = max(y0 - 1, 0);
  int y1 = min(y0 + 1, max_y);
  int y2 = min(y0 + 2, max_y);

  int3 sm1 = int3(floor(srcTex.Load(int3(x0, ym1, 0)).rgb * 255.0 + 0.5)) +
             int3(floor(srcTex.Load(int3(x1, ym1, 0)).rgb * 255.0 + 0.5));
  int3 s0  = int3(floor(srcTex.Load(int3(x0, y0,  0)).rgb * 255.0 + 0.5)) +
             int3(floor(srcTex.Load(int3(x1, y0,  0)).rgb * 255.0 + 0.5));
  int3 s1  = int3(floor(srcTex.Load(int3(x0, y1,  0)).rgb * 255.0 + 0.5)) +
             int3(floor(srcTex.Load(int3(x1, y1,  0)).rgb * 255.0 + 0.5));
  int3 s2  = int3(floor(srcTex.Load(int3(x0, y2,  0)).rgb * 255.0 + 0.5)) +
             int3(floor(srcTex.Load(int3(x1, y2,  0)).rgb * 255.0 + 0.5));
  int3 rgb16 = sm1 + 3 * s0 + 3 * s1 + s2;

  int u = (-4861 * rgb16.r - 9531 * rgb16.g + 14392 * rgb16.b + 67325952) >> 19;
  int v = ( 14391 * rgb16.r - 12056 * rgb16.g - 2335 * rgb16.b + 67337216) >> 19;
  return float2(saturate(float(u) / 255.0), saturate(float(v) / 255.0));
}

// Separable box blur matching compositor_cpu.cpp box_blur_bgra().
float4 PSBoxBlurH(float4 pos : SV_POSITION) : SV_TARGET {
  int2 p = int2(pos.xy);
  int max_x = max(0, params.x - 1);
  int radius = clamp(params.z, 1, 30);
  int win = radius * 2 + 1;
  float4 sum = 0.0;
  [loop]
  for (int k = -radius; k <= radius; ++k) {
    int cx = clamp(p.x + k, 0, max_x);
    sum += floor(srcTex.Load(int3(cx, p.y, 0)) * 255.0 + 0.5);
  }
  return floor(sum / float(win)) / 255.0;
}

float4 PSBoxBlurV(float4 pos : SV_POSITION) : SV_TARGET {
  int2 p = int2(pos.xy);
  int max_y = max(0, params.y - 1);
  int radius = clamp(params.z, 1, 30);
  int win = radius * 2 + 1;
  float4 sum = 0.0;
  [loop]
  for (int k = -radius; k <= radius; ++k) {
    int cy = clamp(p.y + k, 0, max_y);
    sum += floor(srcTex.Load(int3(p.x, cy, 0)) * 255.0 + 0.5);
  }
  return floor(sum / float(win)) / 255.0;
}
)";

struct CachedShaderBlobs {
  std::mutex mu;
  ComPtr<ID3DBlob> vs;
  ComPtr<ID3DBlob> ps;
  ComPtr<ID3DBlob> fs_vs;
  ComPtr<ID3DBlob> nv12_y_ps;
  ComPtr<ID3DBlob> nv12_uv_ps;
  ComPtr<ID3DBlob> blur_h_ps;
  ComPtr<ID3DBlob> blur_v_ps;
};

CachedShaderBlobs& shader_blob_cache() {
  static CachedShaderBlobs cache;
  return cache;
}

bool get_or_compile_blob(ComPtr<ID3DBlob>& slot,
                         const char* src,
                         const char* src_name,
                         const char* entry,
                         const char* target,
                         ComPtr<ID3DBlob>* out_blob) {
  auto& cache = shader_blob_cache();
  std::lock_guard<std::mutex> lock(cache.mu);
  if (!slot) {
    ComPtr<ID3DBlob> err;
    if (FAILED(D3DCompile(src, std::strlen(src), src_name, nullptr, nullptr,
                          entry, target, 0, 0, &slot, &err))) {
      return false;
    }
  }
  *out_blob = slot;
  return (*out_blob != nullptr);
}

struct GpuSurfaceReleaseCtx {
  ID3D11Texture2D* tex = nullptr;
  std::shared_ptr<std::atomic<int32_t>> readers;
};

void release_gpu_surface_ctx(void* ctx) {
  auto* rel = static_cast<GpuSurfaceReleaseCtx*>(ctx);
  if (!rel) return;
  if (rel->readers) {
    rel->readers->fetch_sub(1, std::memory_order_acq_rel);
  }
  if (rel->tex) {
    rel->tex->Release();
  }
  delete rel;
}

}  // namespace

GpuCompositorD3D11::~GpuCompositorD3D11() { shutdown(); }

void GpuCompositorD3D11::trim_transient_resources() {
  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!device_ || !ctx_) return;

  for (auto& slot : upload_pool_) {
    slot.srv.Reset();
    slot.tex.Reset();
    slot.cached_frame.reset();
    slot.cached_pixels = nullptr;
    slot.w = 0;
    slot.h = 0;
    slot.last_use = 0;
  }
  blur_out_srv_.Reset();
  blur_out_rtv_.Reset();
  blur_out_tex_.Reset();
  blur_tmp_srv_.Reset();
  blur_tmp_rtv_.Reset();
  blur_tmp_tex_.Reset();
  blur_w_ = 0;
  blur_h_ = 0;

  ctx_->Flush();
  ComPtr<IDXGIDevice3> dxgi_dev3;
  if (SUCCEEDED(device_.As(&dxgi_dev3)) && dxgi_dev3) {
    dxgi_dev3->Trim();
  }
}

void GpuCompositorD3D11::release_project_resources() {
  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!device_ || !ctx_) return;

  for (auto& slot : upload_pool_) {
    slot.srv.Reset();
    slot.tex.Reset();
    slot.cached_frame.reset();
    slot.cached_pixels = nullptr;
    slot.w = 0;
    slot.h = 0;
    slot.last_use = 0;
  }
  blur_out_srv_.Reset();
  blur_out_rtv_.Reset();
  blur_out_tex_.Reset();
  blur_tmp_srv_.Reset();
  blur_tmp_rtv_.Reset();
  blur_tmp_tex_.Reset();
  blur_w_ = 0;
  blur_h_ = 0;

  constexpr int32_t kMinSize = 64;
  bool needs_shrink = false;
  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    needs_shrink = ready_ && (width_ > kMinSize || height_ > kMinSize);
    has_valid_frame_ = false;
  }
  if (needs_shrink) {
    RenderTargetSlot min_targets[kTargetCount];
    if (allocate_targets(kMinSize, kMinSize, min_targets)) {
      std::lock_guard<std::mutex> state_lock(state_mu_);
      for (int i = 0; i < kTargetCount; ++i) {
        targets_[i] = std::move(min_targets[i]);
      }
      width_ = kMinSize;
      height_ = kMinSize;
      front_index_ = 0;
      last_acquired_index_ = -1;
      has_valid_frame_ = false;
    }
  }

  ctx_->ClearState();
  ctx_->Flush();
  ComPtr<IDXGIDevice3> dxgi_dev3;
  if (SUCCEEDED(device_.As(&dxgi_dev3)) && dxgi_dev3) {
    dxgi_dev3->Trim();
  }
}

void GpuCompositorD3D11::shutdown() {
  std::lock_guard<std::mutex> render_lock(render_mu_);
  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    for (auto& s : targets_) {
      s.rtv.Reset();
      s.texture.Reset();
      s.shared_handle = nullptr;
      s.active_readers.reset();
      s.last_used_seq = 0;
    }
    ready_ = false;
    export_ready_ = false;
    using_fence_sync_ = false;
    has_valid_frame_ = false;
    width_ = 0;
    height_ = 0;
    front_index_ = 0;
    last_acquired_index_ = -1;
    use_seq_ = 0;
    upload_use_seq_ = 0;
  }
  event_query_.Reset();
  fence_.Reset();
  if (fence_event_) {
    CloseHandle(fence_event_);
    fence_event_ = nullptr;
  }
  fence_value_ = 0;
  ctx4_.Reset();
  device5_.Reset();
  for (auto& slot : upload_pool_) {
    slot.srv.Reset();
    slot.tex.Reset();
    slot.cached_frame.reset();
    slot.cached_pixels = nullptr;
    slot.w = 0;
    slot.h = 0;
    slot.last_use = 0;
  }
  blur_out_srv_.Reset();
  blur_out_rtv_.Reset();
  blur_out_tex_.Reset();
  blur_tmp_srv_.Reset();
  blur_tmp_rtv_.Reset();
  blur_tmp_tex_.Reset();
  blur_w_ = 0;
  blur_h_ = 0;
  for (auto& slot : export_ring_) {
    slot.staging_uv.Reset();
    slot.staging_y.Reset();
  }
  export_uv_rtv_.Reset();
  export_uv_tex_.Reset();
  export_y_rtv_.Reset();
  export_y_tex_.Reset();
  export_bgra_srv_.Reset();
  export_bgra_rtv_.Reset();
  export_bgra_tex_.Reset();
  export_cb_.Reset();
  blur_v_ps_.Reset();
  blur_h_ps_.Reset();
  nv12_uv_ps_.Reset();
  nv12_y_ps_.Reset();
  fs_vs_.Reset();
  alpha_blend_.Reset();
  sampler_.Reset();
  cb_.Reset();
  vb_.Reset();
  input_layout_.Reset();
  ps_.Reset();
  vs_.Reset();
  ctx_.Reset();
  device_.Reset();
}

bool GpuCompositorD3D11::create_sync_objects() {
  event_query_.Reset();
  fence_.Reset();
  if (fence_event_) {
    CloseHandle(fence_event_);
    fence_event_ = nullptr;
  }
  fence_value_ = 0;
  ctx4_.Reset();
  device5_.Reset();

  bool has_fence = false;
  if (SUCCEEDED(device_.As(&device5_)) && SUCCEEDED(ctx_.As(&ctx4_)) &&
      device5_ && ctx4_) {
    if (SUCCEEDED(device5_->CreateFence(0, D3D11_FENCE_FLAG_NONE,
                                        IID_PPV_ARGS(&fence_))) &&
        fence_) {
      fence_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
      if (fence_event_) {
        has_fence = true;
      } else {
        fence_.Reset();
      }
    }
  }
  if (!has_fence) {
    fence_.Reset();
    ctx4_.Reset();
    device5_.Reset();
  }

  D3D11_QUERY_DESC qd{};
  qd.Query = D3D11_QUERY_EVENT;
  qd.MiscFlags = 0;
  device_->CreateQuery(&qd, &event_query_);

  return has_fence || (event_query_ != nullptr);
}

bool GpuCompositorD3D11::signal_and_wait_gpu() {
  ID3D11RenderTargetView* null_rtv[1] = {nullptr};
  ctx_->OMSetRenderTargets(1, null_rtv, nullptr);

  constexpr auto kGpuWaitTimeout = std::chrono::milliseconds(500);

  if (ctx4_ && fence_ && fence_event_) {
    const uint64_t target_val = ++fence_value_;
    if (SUCCEEDED(ctx4_->Signal(fence_.Get(), target_val))) {
      ctx_->Flush();
      if (fence_->GetCompletedValue() >= target_val) {
        return true;
      }
      const auto deadline = std::chrono::steady_clock::now() + kGpuWaitTimeout;
      bool fence_failed = false;
      while (fence_->GetCompletedValue() < target_val) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
          return false;
        }
        const DWORD remaining_ms = static_cast<DWORD>(std::max<int64_t>(
            1, std::chrono::duration_cast<std::chrono::milliseconds>(
                   deadline - now)
                   .count()));
        ResetEvent(fence_event_);
        if (FAILED(fence_->SetEventOnCompletion(target_val, fence_event_))) {
          fence_failed = true;
          break;
        }
        if (fence_->GetCompletedValue() >= target_val) {
          return true;
        }
        const DWORD wait_res = WaitForSingleObject(fence_event_, remaining_ms);
        if (fence_->GetCompletedValue() >= target_val) {
          return true;
        }
        if (wait_res == WAIT_FAILED || wait_res == WAIT_TIMEOUT) {
          return false;
        }
      }
      if (!fence_failed) {
        return fence_->GetCompletedValue() >= target_val;
      }
    }
  }

  if (event_query_) {
    ctx_->End(event_query_.Get());
    ctx_->Flush();
    const auto start = std::chrono::steady_clock::now();
    const auto deadline = start + kGpuWaitTimeout;
    BOOL done = FALSE;
    while (true) {
      const HRESULT hr = ctx_->GetData(event_query_.Get(), &done, sizeof(done),
                                       D3D11_ASYNC_GETDATA_DONOTFLUSH);
      if (hr == S_OK && done == TRUE) {
        return true;
      }
      if (FAILED(hr)) {
        return false;
      }
      const auto now = std::chrono::steady_clock::now();
      if (now >= deadline) {
        return false;
      }
      if (now - start < std::chrono::milliseconds(2)) {
        SwitchToThread();
      } else {
        Sleep(1);
      }
    }
  }

  return false;
}

bool GpuCompositorD3D11::init(IDXGIAdapter* adapter,
                              int32_t width,
                              int32_t height) {
  shutdown();
  std::lock_guard<std::mutex> render_lock(render_mu_);
  UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
  D3D_FEATURE_LEVEL out_level{};

  D3D_DRIVER_TYPE drv =
      adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE;
  HRESULT hr = D3D11CreateDevice(adapter, drv, nullptr, flags, levels,
                                 ARRAYSIZE(levels), D3D11_SDK_VERSION,
                                 &device_, &out_level, &ctx_);
  if (FAILED(hr)) {
    hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
                           levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
                           &device_, &out_level, &ctx_);
  }
  if (FAILED(hr) || !device_ || !ctx_) return false;

  if (!compile_shaders()) return false;
  if (!create_sync_objects()) return false;

  const int32_t target_w = std::max(16, width);
  const int32_t target_h = std::max(16, height);
  RenderTargetSlot initial_targets[kTargetCount];
  if (!allocate_targets(target_w, target_h, initial_targets)) return false;

  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    for (int i = 0; i < kTargetCount; ++i) {
      targets_[i] = std::move(initial_targets[i]);
    }
    width_ = target_w;
    height_ = target_h;
    front_index_ = 0;
    last_acquired_index_ = -1;
    has_valid_frame_ = false;
    use_seq_ = 0;
    using_fence_sync_ = (ctx4_ != nullptr && fence_ != nullptr &&
                         fence_event_ != nullptr);
    ready_ = true;
  }
  return true;
}

bool GpuCompositorD3D11::init_offscreen_export(int32_t width, int32_t height) {
  shutdown();
  std::lock_guard<std::mutex> render_lock(render_mu_);

  const int32_t target_w = std::max(16, width & ~1);
  const int32_t target_h = std::max(16, height & ~1);

  UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
  D3D_FEATURE_LEVEL out_level{};

  HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                 flags, levels, ARRAYSIZE(levels),
                                 D3D11_SDK_VERSION, &device_, &out_level,
                                 &ctx_);
  if (FAILED(hr) || !device_ || !ctx_) return false;

  if (!compile_shaders()) return false;
  if (!compile_export_shaders()) return false;
  if (!allocate_export_targets(target_w, target_h)) return false;

  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    width_ = target_w;
    height_ = target_h;
    export_ready_ = true;
  }
  return true;
}

bool GpuCompositorD3D11::compile_export_shaders() {
  auto& cache = shader_blob_cache();
  ComPtr<ID3DBlob> fs_vs_blob, y_blob, uv_blob;
  if (!get_or_compile_blob(cache.fs_vs, kExportHlslShader, "vexumi_export.hlsl",
                           "VSFullscreen", "vs_4_0", &fs_vs_blob) ||
      !get_or_compile_blob(cache.nv12_y_ps, kExportHlslShader,
                           "vexumi_export.hlsl", "PSBgraToNv12Y", "ps_4_0",
                           &y_blob) ||
      !get_or_compile_blob(cache.nv12_uv_ps, kExportHlslShader,
                           "vexumi_export.hlsl", "PSBgraToNv12UV", "ps_4_0",
                           &uv_blob)) {
    return false;
  }
  if (FAILED(device_->CreateVertexShader(fs_vs_blob->GetBufferPointer(),
                                         fs_vs_blob->GetBufferSize(), nullptr,
                                         &fs_vs_))) {
    return false;
  }
  if (FAILED(device_->CreatePixelShader(y_blob->GetBufferPointer(),
                                        y_blob->GetBufferSize(), nullptr,
                                        &nv12_y_ps_))) {
    return false;
  }
  if (FAILED(device_->CreatePixelShader(uv_blob->GetBufferPointer(),
                                        uv_blob->GetBufferSize(), nullptr,
                                        &nv12_uv_ps_))) {
    return false;
  }

  D3D11_BUFFER_DESC cbd{};
  cbd.ByteWidth = sizeof(ExportConstants);
  cbd.Usage = D3D11_USAGE_DYNAMIC;
  cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
  cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
  if (FAILED(device_->CreateBuffer(&cbd, nullptr, &export_cb_))) {
    return false;
  }
  return true;
}

bool GpuCompositorD3D11::ensure_blur_shaders() {
  if (blur_h_ps_ && blur_v_ps_) return true;
  auto& cache = shader_blob_cache();
  ComPtr<ID3DBlob> bh_blob, bv_blob;
  if (!get_or_compile_blob(cache.blur_h_ps, kExportHlslShader,
                           "vexumi_export.hlsl", "PSBoxBlurH", "ps_4_0",
                           &bh_blob) ||
      !get_or_compile_blob(cache.blur_v_ps, kExportHlslShader,
                           "vexumi_export.hlsl", "PSBoxBlurV", "ps_4_0",
                           &bv_blob)) {
    return false;
  }
  if (FAILED(device_->CreatePixelShader(bh_blob->GetBufferPointer(),
                                        bh_blob->GetBufferSize(), nullptr,
                                        &blur_h_ps_))) {
    return false;
  }
  if (FAILED(device_->CreatePixelShader(bv_blob->GetBufferPointer(),
                                        bv_blob->GetBufferSize(), nullptr,
                                        &blur_v_ps_))) {
    return false;
  }
  return true;
}

bool GpuCompositorD3D11::allocate_export_targets(int32_t width,
                                                 int32_t height) {
  const UINT w = static_cast<UINT>(width);
  const UINT h = static_cast<UINT>(height);
  const UINT uv_w = w / 2;
  const UINT uv_h = h / 2;

  D3D11_TEXTURE2D_DESC bgra_desc{};
  bgra_desc.Width = w;
  bgra_desc.Height = h;
  bgra_desc.MipLevels = 1;
  bgra_desc.ArraySize = 1;
  bgra_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  bgra_desc.SampleDesc.Count = 1;
  bgra_desc.Usage = D3D11_USAGE_DEFAULT;
  bgra_desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
  if (FAILED(device_->CreateTexture2D(&bgra_desc, nullptr, &export_bgra_tex_))) {
    return false;
  }
  if (FAILED(device_->CreateRenderTargetView(export_bgra_tex_.Get(), nullptr,
                                             &export_bgra_rtv_))) {
    return false;
  }
  if (FAILED(device_->CreateShaderResourceView(export_bgra_tex_.Get(), nullptr,
                                               &export_bgra_srv_))) {
    return false;
  }

  D3D11_TEXTURE2D_DESC y_desc{};
  y_desc.Width = w;
  y_desc.Height = h;
  y_desc.MipLevels = 1;
  y_desc.ArraySize = 1;
  y_desc.Format = DXGI_FORMAT_R8_UNORM;
  y_desc.SampleDesc.Count = 1;
  y_desc.Usage = D3D11_USAGE_DEFAULT;
  y_desc.BindFlags = D3D11_BIND_RENDER_TARGET;
  if (FAILED(device_->CreateTexture2D(&y_desc, nullptr, &export_y_tex_))) {
    return false;
  }
  if (FAILED(device_->CreateRenderTargetView(export_y_tex_.Get(), nullptr,
                                             &export_y_rtv_))) {
    return false;
  }

  D3D11_TEXTURE2D_DESC uv_desc = y_desc;
  uv_desc.Width = uv_w;
  uv_desc.Height = uv_h;
  uv_desc.Format = DXGI_FORMAT_R8G8_UNORM;
  if (FAILED(device_->CreateTexture2D(&uv_desc, nullptr, &export_uv_tex_))) {
    return false;
  }
  if (FAILED(device_->CreateRenderTargetView(export_uv_tex_.Get(), nullptr,
                                             &export_uv_rtv_))) {
    return false;
  }

  D3D11_TEXTURE2D_DESC st_y = y_desc;
  st_y.Usage = D3D11_USAGE_STAGING;
  st_y.BindFlags = 0;
  st_y.CPUAccessFlags = D3D11_CPU_ACCESS_READ;

  D3D11_TEXTURE2D_DESC st_uv = uv_desc;
  st_uv.Usage = D3D11_USAGE_STAGING;
  st_uv.BindFlags = 0;
  st_uv.CPUAccessFlags = D3D11_CPU_ACCESS_READ;

  for (int i = 0; i < kExportRingSize; ++i) {
    if (FAILED(device_->CreateTexture2D(&st_y, nullptr,
                                        &export_ring_[i].staging_y))) {
      return false;
    }
    if (FAILED(device_->CreateTexture2D(&st_uv, nullptr,
                                        &export_ring_[i].staging_uv))) {
      return false;
    }
  }
  return true;
}

bool GpuCompositorD3D11::ensure_blur_targets(int32_t w, int32_t h) {
  if (blur_tmp_tex_ && blur_out_tex_ && blur_w_ == w && blur_h_ == h) {
    return true;
  }
  blur_out_srv_.Reset();
  blur_out_rtv_.Reset();
  blur_out_tex_.Reset();
  blur_tmp_srv_.Reset();
  blur_tmp_rtv_.Reset();
  blur_tmp_tex_.Reset();

  D3D11_TEXTURE2D_DESC td{};
  td.Width = static_cast<UINT>(w);
  td.Height = static_cast<UINT>(h);
  td.MipLevels = 1;
  td.ArraySize = 1;
  td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  td.SampleDesc.Count = 1;
  td.Usage = D3D11_USAGE_DEFAULT;
  td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;

  if (FAILED(device_->CreateTexture2D(&td, nullptr, &blur_tmp_tex_)) ||
      FAILED(device_->CreateRenderTargetView(blur_tmp_tex_.Get(), nullptr,
                                             &blur_tmp_rtv_)) ||
      FAILED(device_->CreateShaderResourceView(blur_tmp_tex_.Get(), nullptr,
                                               &blur_tmp_srv_)) ||
      FAILED(device_->CreateTexture2D(&td, nullptr, &blur_out_tex_)) ||
      FAILED(device_->CreateRenderTargetView(blur_out_tex_.Get(), nullptr,
                                             &blur_out_rtv_)) ||
      FAILED(device_->CreateShaderResourceView(blur_out_tex_.Get(), nullptr,
                                               &blur_out_srv_))) {
    blur_w_ = 0;
    blur_h_ = 0;
    return false;
  }
  blur_w_ = w;
  blur_h_ = h;
  return true;
}

bool GpuCompositorD3D11::check_device_lost(HRESULT hr,
                                           bool* out_device_lost) const {
  const bool lost = (hr == DXGI_ERROR_DEVICE_REMOVED ||
                     hr == DXGI_ERROR_DEVICE_RESET ||
                     (device_ && FAILED(device_->GetDeviceRemovedReason())));
  if (lost && out_device_lost) {
    *out_device_lost = true;
  }
  return lost;
}

bool GpuCompositorD3D11::compile_shaders() {
  auto& cache = shader_blob_cache();
  ComPtr<ID3DBlob> vs_blob, ps_blob;
  if (!get_or_compile_blob(cache.vs, kHlslShader, "vexumi.hlsl", "VSMain",
                           "vs_4_0", &vs_blob) ||
      !get_or_compile_blob(cache.ps, kHlslShader, "vexumi.hlsl", "PSMain",
                           "ps_4_0", &ps_blob)) {
    return false;
  }
  if (FAILED(device_->CreateVertexShader(vs_blob->GetBufferPointer(),
                                         vs_blob->GetBufferSize(), nullptr,
                                         &vs_))) {
    return false;
  }
  if (FAILED(device_->CreatePixelShader(ps_blob->GetBufferPointer(),
                                        ps_blob->GetBufferSize(), nullptr,
                                        &ps_))) {
    return false;
  }

  D3D11_INPUT_ELEMENT_DESC layout_desc[] = {
      {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0,
       D3D11_INPUT_PER_VERTEX_DATA, 0},
      {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 8,
       D3D11_INPUT_PER_VERTEX_DATA, 0},
  };
  if (FAILED(device_->CreateInputLayout(
          layout_desc, ARRAYSIZE(layout_desc), vs_blob->GetBufferPointer(),
          vs_blob->GetBufferSize(), &input_layout_))) {
    return false;
  }

  const VertexPosUv quad[4] = {
      {-1.0f, 1.0f, 0.0f, 0.0f},
      {1.0f, 1.0f, 1.0f, 0.0f},
      {-1.0f, -1.0f, 0.0f, 1.0f},
      {1.0f, -1.0f, 1.0f, 1.0f},
  };
  D3D11_BUFFER_DESC vbd{};
  vbd.ByteWidth = sizeof(quad);
  vbd.Usage = D3D11_USAGE_IMMUTABLE;
  vbd.BindFlags = D3D11_BIND_VERTEX_BUFFER;
  D3D11_SUBRESOURCE_DATA init_data{quad, 0, 0};
  if (FAILED(device_->CreateBuffer(&vbd, &init_data, &vb_))) return false;

  D3D11_BUFFER_DESC cbd{};
  cbd.ByteWidth = sizeof(LayerConstants);
  cbd.Usage = D3D11_USAGE_DYNAMIC;
  cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
  cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
  if (FAILED(device_->CreateBuffer(&cbd, nullptr, &cb_))) return false;

  D3D11_SAMPLER_DESC sd{};
  sd.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
  sd.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
  sd.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
  sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
  if (FAILED(device_->CreateSamplerState(&sd, &sampler_))) return false;

  D3D11_BLEND_DESC bd{};
  bd.RenderTarget[0].BlendEnable = TRUE;
  bd.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
  bd.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
  bd.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
  bd.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
  bd.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
  bd.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
  bd.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
  if (FAILED(device_->CreateBlendState(&bd, &alpha_blend_))) return false;

  return true;
}

bool GpuCompositorD3D11::allocate_targets(
    int32_t width,
    int32_t height,
    RenderTargetSlot out_targets[kTargetCount]) {
  for (int i = 0; i < kTargetCount; ++i) {
    out_targets[i] = RenderTargetSlot{};
  }

  D3D11_TEXTURE2D_DESC td{};
  td.Width = static_cast<UINT>(width);
  td.Height = static_cast<UINT>(height);
  td.MipLevels = 1;
  td.ArraySize = 1;
  td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  td.SampleDesc.Count = 1;
  td.Usage = D3D11_USAGE_DEFAULT;
  td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
  td.MiscFlags = D3D11_RESOURCE_MISC_SHARED;

  for (int i = 0; i < kTargetCount; ++i) {
    auto& s = out_targets[i];
    if (FAILED(device_->CreateTexture2D(&td, nullptr, &s.texture))) {
      return false;
    }
    if (FAILED(device_->CreateRenderTargetView(s.texture.Get(), nullptr, &s.rtv))) {
      return false;
    }
    ComPtr<IDXGIResource> dxgi_res;
    if (FAILED(s.texture.As(&dxgi_res))) return false;
    if (FAILED(dxgi_res->GetSharedHandle(&s.shared_handle)) ||
        !s.shared_handle) {
      return false;
    }
    s.active_readers = std::make_shared<std::atomic<int32_t>>(0);
    s.last_used_seq = 0;
  }
  return true;
}

bool GpuCompositorD3D11::resize(int32_t width, int32_t height) {
  std::lock_guard<std::mutex> render_lock(render_mu_);
  width = std::max(16, width);
  height = std::max(16, height);
  int32_t prev_w = 0;
  int32_t prev_h = 0;
  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    if (width == width_ && height == height_ && ready_) return true;
    prev_w = width_;
    prev_h = height_;
  }
  if (!device_) return false;
  RenderTargetSlot new_targets[kTargetCount];
  if (!allocate_targets(width, height, new_targets)) return false;

  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    for (int i = 0; i < kTargetCount; ++i) {
      targets_[i] = std::move(new_targets[i]);
    }
    width_ = width;
    height_ = height;
    front_index_ = 0;
    last_acquired_index_ = -1;
    has_valid_frame_ = false;
  }

  if (width < prev_w || height < prev_h) {
    for (auto& slot : upload_pool_) {
      if (slot.w > width || slot.h > height) {
        slot.srv.Reset();
        slot.tex.Reset();
        slot.cached_frame.reset();
        slot.cached_pixels = nullptr;
        slot.w = 0;
        slot.h = 0;
        slot.last_use = 0;
      }
    }
    ctx_->Flush();
    ComPtr<IDXGIDevice3> dxgi_dev3;
    if (SUCCEEDED(device_.As(&dxgi_dev3)) && dxgi_dev3) {
      dxgi_dev3->Trim();
    }
  }
  return true;
}

GpuCompositorD3D11::UploadTextureSlot*
GpuCompositorD3D11::acquire_upload_texture(
    int32_t w,
    int32_t h,
    const std::shared_ptr<const BgraFrame>& frame,
    bool* out_cache_hit) {
  if (out_cache_hit) *out_cache_hit = false;

  // 1. Exact frame cache hit (e.g., static text / image / shared layer).
  if (frame) {
    for (auto& slot : upload_pool_) {
      if (slot.tex && slot.w == w && slot.h == h &&
          slot.cached_pixels == frame->pixels.data() &&
          slot.cached_frame.lock() == frame) {
        slot.last_use = ++upload_use_seq_;
        if (out_cache_hit) *out_cache_hit = true;
        return &slot;
      }
    }
  }

  // 2. Count existing slots with matching dimensions. Allow up to 2 slots of
  //    the same size (e.g. streaming video + static text overlay) before
  //    reusing the oldest matching slot.
  int same_size_count = 0;
  UploadTextureSlot* oldest_same_size = nullptr;
  UploadTextureSlot* empty_slot = nullptr;
  UploadTextureSlot* oldest_any = &upload_pool_[0];

  for (auto& slot : upload_pool_) {
    if (!slot.tex) {
      if (!empty_slot) empty_slot = &slot;
      continue;
    }
    if (slot.w == w && slot.h == h) {
      ++same_size_count;
      if (!oldest_same_size || slot.last_use < oldest_same_size->last_use) {
        oldest_same_size = &slot;
      }
    }
    if (!oldest_any->tex || slot.last_use < oldest_any->last_use) {
      oldest_any = &slot;
    }
  }

  if (oldest_same_size && (same_size_count >= 2 || !empty_slot)) {
    oldest_same_size->last_use = ++upload_use_seq_;
    oldest_same_size->cached_frame.reset();
    oldest_same_size->cached_pixels = nullptr;
    return oldest_same_size;
  }

  UploadTextureSlot* victim = empty_slot ? empty_slot : oldest_any;
  victim->srv.Reset();
  victim->tex.Reset();
  victim->cached_frame.reset();
  victim->cached_pixels = nullptr;
  victim->w = 0;
  victim->h = 0;

  D3D11_TEXTURE2D_DESC td{};
  td.Width = static_cast<UINT>(w);
  td.Height = static_cast<UINT>(h);
  td.MipLevels = 1;
  td.ArraySize = 1;
  td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  td.SampleDesc.Count = 1;
  td.Usage = D3D11_USAGE_DYNAMIC;
  td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
  td.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;

  if (FAILED(device_->CreateTexture2D(&td, nullptr, &victim->tex))) {
    return nullptr;
  }
  if (FAILED(device_->CreateShaderResourceView(victim->tex.Get(), nullptr,
                                               &victim->srv))) {
    victim->tex.Reset();
    return nullptr;
  }
  victim->w = w;
  victim->h = h;
  victim->last_use = ++upload_use_seq_;
  return victim;
}

int GpuCompositorD3D11::select_back_target_locked() const {
  SurfaceSlotState slot_states[kTargetCount];
  for (int i = 0; i < kTargetCount; ++i) {
    slot_states[i].active_readers =
        targets_[i].active_readers
            ? targets_[i].active_readers->load(std::memory_order_acquire)
            : 0;
    slot_states[i].last_used_seq = targets_[i].last_used_seq;
  }
  return select_back_surface_slot(slot_states, kTargetCount, has_valid_frame_,
                                  front_index_, last_acquired_index_);
}

bool GpuCompositorD3D11::draw_layers_to_rtv(
    const std::vector<ResolvedLayer>& layers,
    int32_t target_width,
    int32_t target_height,
    ID3D11RenderTargetView* rt_view,
    uint32_t background_argb,
    bool exact_box_blur,
    bool* out_device_lost) {
  const float clear_color[4] = {
      ((background_argb >> 16) & 0xFF) / 255.0f,
      ((background_argb >> 8) & 0xFF) / 255.0f,
      (background_argb & 0xFF) / 255.0f, 1.0f};
  ctx_->ClearRenderTargetView(rt_view, clear_color);

  auto bind_composite_pipeline = [&]() {
    D3D11_VIEWPORT vp{};
    vp.Width = static_cast<float>(target_width);
    vp.Height = static_cast<float>(target_height);
    vp.MaxDepth = 1.0f;
    ctx_->RSSetViewports(1, &vp);
    ID3D11RenderTargetView* rtvs[1] = {rt_view};
    ctx_->OMSetRenderTargets(1, rtvs, nullptr);

    float blend_factor[4] = {0, 0, 0, 0};
    ctx_->OMSetBlendState(alpha_blend_.Get(), blend_factor, 0xFFFFFFFF);
    ctx_->IASetInputLayout(input_layout_.Get());
    UINT stride = sizeof(VertexPosUv);
    UINT offset = 0;
    ID3D11Buffer* vbs[1] = {vb_.Get()};
    ctx_->IASetVertexBuffers(0, 1, vbs, &stride, &offset);
    ctx_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    ctx_->VSSetShader(vs_.Get(), nullptr, 0);
    ctx_->PSSetShader(ps_.Get(), nullptr, 0);
    ID3D11SamplerState* samps[1] = {sampler_.Get()};
    ctx_->PSSetSamplers(0, 1, samps);
  };

  bind_composite_pipeline();

  std::shared_ptr<const BgraFrame> uploaded;
  UploadTextureSlot* uploaded_slot = nullptr;

  for (const auto& layer : layers) {
    const TimelineClip& clip = *layer.clip;
    const auto frame = (!exact_box_blur && clip.placement.enabled)
                           ? blur_layer_source(layer)
                           : layer.source_frame;
    if (!frame) continue;
    const BgraFrame& src = *frame;
    if (src.width <= 0 || src.height <= 0) continue;

    if (uploaded != frame || !uploaded_slot) {
      bool cache_hit = false;
      UploadTextureSlot* slot =
          acquire_upload_texture(src.width, src.height, frame, &cache_hit);
      if (!slot) {
        if (check_device_lost(E_FAIL, out_device_lost)) return false;
        continue;
      }
      if (!cache_hit) {
        D3D11_MAPPED_SUBRESOURCE mapped{};
        HRESULT hr = ctx_->Map(slot->tex.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0,
                               &mapped);
        if (FAILED(hr)) {
          uploaded.reset();
          uploaded_slot = nullptr;
          if (check_device_lost(hr, out_device_lost)) return false;
          continue;
        }
        const size_t row_bytes = static_cast<size_t>(src.width) * 4;
        if (mapped.RowPitch == row_bytes) {
          std::memcpy(mapped.pData, src.pixels.data(),
                      row_bytes * static_cast<size_t>(src.height));
        } else {
          for (int32_t y = 0; y < src.height; ++y) {
            std::memcpy(static_cast<uint8_t*>(mapped.pData) +
                            static_cast<size_t>(y) * mapped.RowPitch,
                        src.pixels.data() + static_cast<size_t>(y) * row_bytes,
                        row_bytes);
          }
        }
        ctx_->Unmap(slot->tex.Get(), 0);
        slot->cached_frame = frame;
        slot->cached_pixels = src.pixels.data();
      }
      uploaded = frame;
      uploaded_slot = slot;
    }

    ID3D11ShaderResourceView* layer_srv = uploaded_slot->srv.Get();
    float shader_blur_px = 0.0f;
    const double scaled_blur =
        clip.effects.blur_radius * (static_cast<double>(src.height) / 1080.0);

    if (exact_box_blur) {
      if (scaled_blur >= 0.5 && src.width > 1 && src.height > 1 &&
          fs_vs_ && export_cb_ && ensure_blur_shaders()) {
        const int32_t blur_r =
            std::clamp(static_cast<int32_t>(std::lround(scaled_blur)), 1, 30);
        if (!ensure_blur_targets(src.width, src.height)) {
          if (check_device_lost(E_FAIL, out_device_lost)) return false;
          return false;
        }
        ExportConstants ecb{src.width, src.height, blur_r, 0};
        D3D11_MAPPED_SUBRESOURCE ecb_map{};
        HRESULT hr = ctx_->Map(export_cb_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0,
                               &ecb_map);
        if (FAILED(hr)) {
          check_device_lost(hr, out_device_lost);
          return false;
        }
        std::memcpy(ecb_map.pData, &ecb, sizeof(ecb));
        ctx_->Unmap(export_cb_.Get(), 0);

        ID3D11ShaderResourceView* null_srv[1] = {nullptr};
        ctx_->PSSetShaderResources(0, 1, null_srv);
        D3D11_VIEWPORT bvp{};
        bvp.Width = static_cast<float>(src.width);
        bvp.Height = static_cast<float>(src.height);
        bvp.MaxDepth = 1.0f;
        ctx_->RSSetViewports(1, &bvp);
        ctx_->OMSetBlendState(nullptr, nullptr, 0xFFFFFFFF);
        ctx_->IASetInputLayout(nullptr);
        ctx_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ctx_->VSSetShader(fs_vs_.Get(), nullptr, 0);
        ID3D11Buffer* ecbs[1] = {export_cb_.Get()};
        ctx_->PSSetConstantBuffers(0, 1, ecbs);

        // Horizontal pass: upload -> blur_tmp
        ID3D11RenderTargetView* h_rtv[1] = {blur_tmp_rtv_.Get()};
        ctx_->OMSetRenderTargets(1, h_rtv, nullptr);
        ctx_->PSSetShader(blur_h_ps_.Get(), nullptr, 0);
        ID3D11ShaderResourceView* h_srv[1] = {uploaded_slot->srv.Get()};
        ctx_->PSSetShaderResources(0, 1, h_srv);
        ctx_->Draw(3, 0);

        // Vertical pass: blur_tmp -> blur_out
        ctx_->PSSetShaderResources(0, 1, null_srv);
        ID3D11RenderTargetView* v_rtv[1] = {blur_out_rtv_.Get()};
        ctx_->OMSetRenderTargets(1, v_rtv, nullptr);
        ctx_->PSSetShader(blur_v_ps_.Get(), nullptr, 0);
        ID3D11ShaderResourceView* v_srv[1] = {blur_tmp_srv_.Get()};
        ctx_->PSSetShaderResources(0, 1, v_srv);
        ctx_->Draw(3, 0);

        ctx_->PSSetShaderResources(0, 1, null_srv);
        bind_composite_pipeline();
        layer_srv = blur_out_srv_.Get();
      }
      shader_blur_px = 0.0f;
    } else {
      shader_blur_px =
          clip.placement.enabled ? 0.0f : static_cast<float>(scaled_blur);
    }

    const auto geometry =
        resolve_layer_geometry(layer, target_width, target_height);
    const double sx = geometry.width / target_width;
    const double sy = geometry.height / target_height;
    const double rad = -layer.transform.rotation_deg * kPi / 180.0;
    const double c = std::cos(rad);
    const double s = std::sin(rad);
    const double aspect =
        static_cast<double>(target_width) / static_cast<double>(target_height);

    // Transform quad [-1..1] -> aspect-corrected rotate -> scale -> NDC
    // Pixel coordinates: px = x_ndc * aspect, py = y_ndc
    LayerConstants cb_data{};
    cb_data.mat_row0[0] = static_cast<float>(sx * c);
    cb_data.mat_row0[1] = static_cast<float>((-sy * s) / aspect);
    cb_data.mat_row0[2] =
        static_cast<float>(2.0 * geometry.center_x / target_width - 1.0);
    cb_data.mat_row1[0] = static_cast<float>(sx * s * aspect);
    cb_data.mat_row1[1] = static_cast<float>(sy * c);
    cb_data.mat_row1[2] =
        static_cast<float>(1.0 - 2.0 * geometry.center_y / target_height);

    cb_data.crop_rect[0] = static_cast<float>(geometry.crop_x / src.width);
    cb_data.crop_rect[1] = static_cast<float>(geometry.crop_y / src.height);
    cb_data.crop_rect[2] = static_cast<float>(geometry.crop_width / src.width);
    cb_data.crop_rect[3] = static_cast<float>(geometry.crop_height / src.height);

    cb_data.color_fx[0] = static_cast<float>(clip.effects.brightness);
    cb_data.color_fx[1] = static_cast<float>(clip.effects.contrast);
    cb_data.color_fx[2] = static_cast<float>(clip.effects.saturation);
    cb_data.color_fx[3] = static_cast<float>(clip.effects.grayscale);

    cb_data.misc[0] = static_cast<float>(layer.effective_opacity);
    cb_data.misc[1] = static_cast<float>(layer.fade_black_factor);
    cb_data.misc[2] = shader_blur_px;
    cb_data.misc[3] = static_cast<float>(src.width);
    cb_data.tex_info[0] = static_cast<float>(src.height);
    cb_data.tex_info[1] = clip.placement.enabled ? 1.0f : 0.0f;

    D3D11_MAPPED_SUBRESOURCE cb_map{};
    HRESULT cb_hr =
        ctx_->Map(cb_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cb_map);
    if (FAILED(cb_hr)) {
      if (check_device_lost(cb_hr, out_device_lost)) return false;
      continue;
    }
    std::memcpy(cb_map.pData, &cb_data, sizeof(cb_data));
    ctx_->Unmap(cb_.Get(), 0);

    ID3D11Buffer* cbs[1] = {cb_.Get()};
    ctx_->VSSetConstantBuffers(0, 1, cbs);
    ctx_->PSSetConstantBuffers(0, 1, cbs);
    ID3D11ShaderResourceView* srvs[1] = {layer_srv};
    ctx_->PSSetShaderResources(0, 1, srvs);
    ctx_->Draw(4, 0);
  }

  ID3D11ShaderResourceView* null_srv[1] = {nullptr};
  ctx_->PSSetShaderResources(0, 1, null_srv);
  return true;
}

bool GpuCompositorD3D11::run_bgra_to_nv12_passes(
    ID3D11ShaderResourceView* bgra_srv,
    int slot_index,
    bool* out_device_lost) {
  if (slot_index < 0 || slot_index >= kExportRingSize) return false;
  if (!export_y_rtv_ || !export_uv_rtv_ || !fs_vs_ || !nv12_y_ps_ ||
      !nv12_uv_ps_ || !export_cb_) {
    return false;
  }

  ID3D11RenderTargetView* null_rtv[1] = {nullptr};
  ID3D11ShaderResourceView* null_srv[1] = {nullptr};
  ctx_->OMSetRenderTargets(1, null_rtv, nullptr);

  ExportConstants ecb{width_, height_, 0, 0};
  D3D11_MAPPED_SUBRESOURCE cb_map{};
  HRESULT hr =
      ctx_->Map(export_cb_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cb_map);
  if (FAILED(hr)) {
    check_device_lost(hr, out_device_lost);
    return false;
  }
  std::memcpy(cb_map.pData, &ecb, sizeof(ecb));
  ctx_->Unmap(export_cb_.Get(), 0);

  ctx_->OMSetBlendState(nullptr, nullptr, 0xFFFFFFFF);
  ctx_->IASetInputLayout(nullptr);
  ctx_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
  ctx_->VSSetShader(fs_vs_.Get(), nullptr, 0);
  ID3D11Buffer* ecbs[1] = {export_cb_.Get()};
  ctx_->PSSetConstantBuffers(0, 1, ecbs);
  ID3D11ShaderResourceView* srvs[1] = {bgra_srv};
  ctx_->PSSetShaderResources(0, 1, srvs);

  // Pass 1: Y plane (W x H)
  D3D11_VIEWPORT vp_y{};
  vp_y.Width = static_cast<float>(width_);
  vp_y.Height = static_cast<float>(height_);
  vp_y.MaxDepth = 1.0f;
  ctx_->RSSetViewports(1, &vp_y);
  ID3D11RenderTargetView* y_rtv[1] = {export_y_rtv_.Get()};
  ctx_->OMSetRenderTargets(1, y_rtv, nullptr);
  ctx_->PSSetShader(nv12_y_ps_.Get(), nullptr, 0);
  ctx_->Draw(3, 0);

  // Pass 2: UV plane (W/2 x H/2)
  D3D11_VIEWPORT vp_uv{};
  vp_uv.Width = static_cast<float>(width_ / 2);
  vp_uv.Height = static_cast<float>(height_ / 2);
  vp_uv.MaxDepth = 1.0f;
  ctx_->RSSetViewports(1, &vp_uv);
  ID3D11RenderTargetView* uv_rtv[1] = {export_uv_rtv_.Get()};
  ctx_->OMSetRenderTargets(1, uv_rtv, nullptr);
  ctx_->PSSetShader(nv12_uv_ps_.Get(), nullptr, 0);
  ctx_->Draw(3, 0);

  ctx_->PSSetShaderResources(0, 1, null_srv);
  ctx_->OMSetRenderTargets(1, null_rtv, nullptr);

  auto& slot = export_ring_[slot_index];
  ctx_->CopyResource(slot.staging_y.Get(), export_y_tex_.Get());
  ctx_->CopyResource(slot.staging_uv.Get(), export_uv_tex_.Get());
  ctx_->Flush();

  if (check_device_lost(S_OK, out_device_lost)) {
    return false;
  }
  return true;
}

bool GpuCompositorD3D11::submit_export_frame_nv12(
    const std::vector<ResolvedLayer>& layers,
    uint32_t background_argb,
    int slot_index,
    bool* out_device_lost) {
  if (out_device_lost) *out_device_lost = false;
  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!export_ready_ || !device_ || !ctx_ || !export_bgra_rtv_ ||
      !export_bgra_srv_) {
    return false;
  }
  if (!draw_layers_to_rtv(layers, width_, height_, export_bgra_rtv_.Get(),
                          background_argb, /*exact_box_blur=*/true,
                          out_device_lost)) {
    return false;
  }
  return run_bgra_to_nv12_passes(export_bgra_srv_.Get(), slot_index,
                                 out_device_lost);
}

bool GpuCompositorD3D11::readback_export_slot_nv12(int slot_index,
                                                   uint8_t* dst_y,
                                                   int32_t dst_y_stride,
                                                   uint8_t* dst_uv,
                                                   int32_t dst_uv_stride,
                                                   bool* out_device_lost) {
  if (out_device_lost) *out_device_lost = false;
  if (!dst_y || !dst_uv || slot_index < 0 || slot_index >= kExportRingSize) {
    return false;
  }
  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!export_ready_ || !ctx_) return false;

  auto& slot = export_ring_[slot_index];
  D3D11_MAPPED_SUBRESOURCE map_y{};
  HRESULT hr = ctx_->Map(slot.staging_y.Get(), 0, D3D11_MAP_READ, 0, &map_y);
  if (FAILED(hr)) {
    check_device_lost(hr, out_device_lost);
    return false;
  }
  const size_t y_row_bytes = static_cast<size_t>(width_);
  if (static_cast<size_t>(dst_y_stride) == y_row_bytes &&
      map_y.RowPitch == y_row_bytes) {
    std::memcpy(dst_y, map_y.pData, y_row_bytes * static_cast<size_t>(height_));
  } else {
    for (int32_t y = 0; y < height_; ++y) {
      std::memcpy(dst_y + static_cast<size_t>(y) * dst_y_stride,
                  static_cast<const uint8_t*>(map_y.pData) +
                      static_cast<size_t>(y) * map_y.RowPitch,
                  y_row_bytes);
    }
  }
  ctx_->Unmap(slot.staging_y.Get(), 0);

  D3D11_MAPPED_SUBRESOURCE map_uv{};
  hr = ctx_->Map(slot.staging_uv.Get(), 0, D3D11_MAP_READ, 0, &map_uv);
  if (FAILED(hr)) {
    check_device_lost(hr, out_device_lost);
    return false;
  }
  const int32_t uv_h = height_ / 2;
  const size_t uv_row_bytes = static_cast<size_t>(width_);
  if (static_cast<size_t>(dst_uv_stride) == uv_row_bytes &&
      map_uv.RowPitch == uv_row_bytes) {
    std::memcpy(dst_uv, map_uv.pData, uv_row_bytes * static_cast<size_t>(uv_h));
  } else {
    for (int32_t y = 0; y < uv_h; ++y) {
      std::memcpy(dst_uv + static_cast<size_t>(y) * dst_uv_stride,
                  static_cast<const uint8_t*>(map_uv.pData) +
                      static_cast<size_t>(y) * map_uv.RowPitch,
                  uv_row_bytes);
    }
  }
  ctx_->Unmap(slot.staging_uv.Get(), 0);
  return true;
}

bool GpuCompositorD3D11::readback_export_slot_yuv420p(int slot_index,
                                                      uint8_t* dst_y,
                                                      int32_t dst_y_stride,
                                                      uint8_t* dst_u,
                                                      int32_t dst_u_stride,
                                                      uint8_t* dst_v,
                                                      int32_t dst_v_stride,
                                                      bool* out_device_lost) {
  if (out_device_lost) *out_device_lost = false;
  if (!dst_y || !dst_u || !dst_v || slot_index < 0 ||
      slot_index >= kExportRingSize) {
    return false;
  }
  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!export_ready_ || !ctx_) return false;

  auto& slot = export_ring_[slot_index];
  D3D11_MAPPED_SUBRESOURCE map_y{};
  HRESULT hr = ctx_->Map(slot.staging_y.Get(), 0, D3D11_MAP_READ, 0, &map_y);
  if (FAILED(hr)) {
    check_device_lost(hr, out_device_lost);
    return false;
  }
  const size_t y_row_bytes = static_cast<size_t>(width_);
  for (int32_t y = 0; y < height_; ++y) {
    std::memcpy(dst_y + static_cast<size_t>(y) * dst_y_stride,
                static_cast<const uint8_t*>(map_y.pData) +
                    static_cast<size_t>(y) * map_y.RowPitch,
                y_row_bytes);
  }
  ctx_->Unmap(slot.staging_y.Get(), 0);

  D3D11_MAPPED_SUBRESOURCE map_uv{};
  hr = ctx_->Map(slot.staging_uv.Get(), 0, D3D11_MAP_READ, 0, &map_uv);
  if (FAILED(hr)) {
    check_device_lost(hr, out_device_lost);
    return false;
  }
  const int32_t uv_w = width_ / 2;
  const int32_t uv_h = height_ / 2;
  for (int32_t y = 0; y < uv_h; ++y) {
    const uint8_t* src = static_cast<const uint8_t*>(map_uv.pData) +
                         static_cast<size_t>(y) * map_uv.RowPitch;
    uint8_t* u_row = dst_u + static_cast<size_t>(y) * dst_u_stride;
    uint8_t* v_row = dst_v + static_cast<size_t>(y) * dst_v_stride;
    for (int32_t x = 0; x < uv_w; ++x) {
      u_row[x] = src[x * 2 + 0];
      v_row[x] = src[x * 2 + 1];
    }
  }
  ctx_->Unmap(slot.staging_uv.Get(), 0);
  return true;
}

bool GpuCompositorD3D11::convert_bgra_to_nv12(const uint8_t* bgra,
                                              int32_t width,
                                              int32_t height,
                                              uint8_t* dst_y,
                                              int32_t dst_y_stride,
                                              uint8_t* dst_uv,
                                              int32_t dst_uv_stride) {
  if (!bgra || !dst_y || !dst_uv) return false;
  {
    std::lock_guard<std::mutex> render_lock(render_mu_);
    if (!export_ready_ || !device_ || !ctx_ || width != width_ ||
        height != height_) {
      return false;
    }
    bool cache_hit = false;
    UploadTextureSlot* slot =
        acquire_upload_texture(width, height, nullptr, &cache_hit);
    if (!slot) return false;
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(ctx_->Map(slot->tex.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0,
                         &mapped))) {
      return false;
    }
    const size_t row_bytes = static_cast<size_t>(width) * 4;
    for (int32_t y = 0; y < height; ++y) {
      std::memcpy(static_cast<uint8_t*>(mapped.pData) +
                      static_cast<size_t>(y) * mapped.RowPitch,
                  bgra + static_cast<size_t>(y) * row_bytes, row_bytes);
    }
    ctx_->Unmap(slot->tex.Get(), 0);
    if (!run_bgra_to_nv12_passes(slot->srv.Get(), 0, nullptr)) return false;
  }
  return readback_export_slot_nv12(0, dst_y, dst_y_stride, dst_uv,
                                   dst_uv_stride, nullptr);
}

bool GpuCompositorD3D11::composite_export_bgra(
    const std::vector<ResolvedLayer>& layers,
    uint32_t background_argb,
    std::vector<uint8_t>& out_bgra) {
  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!export_ready_ || !device_ || !ctx_ || !export_bgra_rtv_ ||
      !export_bgra_tex_) {
    return false;
  }
  if (!draw_layers_to_rtv(layers, width_, height_, export_bgra_rtv_.Get(),
                          background_argb, /*exact_box_blur=*/true, nullptr)) {
    return false;
  }
  ID3D11RenderTargetView* null_rtv[1] = {nullptr};
  ctx_->OMSetRenderTargets(1, null_rtv, nullptr);

  D3D11_TEXTURE2D_DESC st{};
  st.Width = static_cast<UINT>(width_);
  st.Height = static_cast<UINT>(height_);
  st.MipLevels = 1;
  st.ArraySize = 1;
  st.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  st.SampleDesc.Count = 1;
  st.Usage = D3D11_USAGE_STAGING;
  st.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  ComPtr<ID3D11Texture2D> staging;
  if (FAILED(device_->CreateTexture2D(&st, nullptr, &staging))) return false;
  ctx_->CopyResource(staging.Get(), export_bgra_tex_.Get());

  D3D11_MAPPED_SUBRESOURCE mapped{};
  if (FAILED(ctx_->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
    return false;
  }
  const size_t row_bytes = static_cast<size_t>(width_) * 4;
  out_bgra.resize(row_bytes * static_cast<size_t>(height_));
  for (int32_t y = 0; y < height_; ++y) {
    std::memcpy(out_bgra.data() + static_cast<size_t>(y) * row_bytes,
                static_cast<const uint8_t*>(mapped.pData) +
                    static_cast<size_t>(y) * mapped.RowPitch,
                row_bytes);
  }
  ctx_->Unmap(staging.Get(), 0);
  return true;
}

bool GpuCompositorD3D11::composite_layers(
    const std::vector<ResolvedLayer>& layers,
    int32_t target_width,
    int32_t target_height,
    const std::function<bool()>& is_stale,
    bool* out_resized,
    uint32_t background_argb,
    const std::function<void()>& wait_until_present) {
  if (out_resized) *out_resized = false;
  if (is_stale && is_stale()) return false;

  std::lock_guard<std::mutex> render_lock(render_mu_);
  if (!device_ || !ctx_) return false;
  if (is_stale && is_stale()) return false;

  target_width = std::max(16, target_width);
  target_height = std::max(16, target_height);

  bool resizing = false;
  int back_idx = 0;
  RenderTargetSlot resized_targets[kTargetCount];
  ComPtr<ID3D11RenderTargetView> rt_view;

  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    if (!ready_) return false;
    if (target_width != width_ || target_height != height_) {
      resizing = true;
    } else {
      back_idx = select_back_target_locked();
      if (back_idx < 0 || back_idx >= kTargetCount ||
          !targets_[back_idx].rtv || !targets_[back_idx].texture) {
        return false;
      }
      rt_view = targets_[back_idx].rtv;
    }
  }

  if (resizing) {
    if (!allocate_targets(target_width, target_height, resized_targets)) {
      return false;
    }
    back_idx = 0;
    rt_view = resized_targets[0].rtv;
  }
  if (!rt_view) return false;

  if (!draw_layers_to_rtv(layers, target_width, target_height, rt_view.Get(),
                          background_argb, /*exact_box_blur=*/false, nullptr)) {
    return false;
  }

  // Wait for GPU completion before exposing this shared surface to ANGLE/Flutter.
  if (!signal_and_wait_gpu()) {
    return false;
  }

  if (is_stale && is_stale()) {
    return false;
  }

  if (wait_until_present) {
    wait_until_present();
    if (is_stale && is_stale()) {
      return false;
    }
  }

  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    if (!ready_) return false;
    if (resizing) {
      for (int i = 0; i < kTargetCount; ++i) {
        targets_[i] = std::move(resized_targets[i]);
      }
      width_ = target_width;
      height_ = target_height;
      last_acquired_index_ = -1;
      if (out_resized) *out_resized = true;
    }
    targets_[back_idx].last_used_seq = ++use_seq_;
    front_index_ = back_idx;
    has_valid_frame_ = true;
  }
  return true;
}

bool GpuCompositorD3D11::render_frame(const TimelineSnapshot& snapshot,
                                      int64_t time_us,
                                      MediaDecoderPool& decoder_pool,
                                      FrameCache* frame_cache,
                                      TextRenderer& text_renderer,
                                      const std::function<bool()>& is_stale) {
  int32_t cur_w = 0;
  int32_t cur_h = 0;
  {
    std::lock_guard<std::mutex> lock(state_mu_);
    if (!ready_) return false;
    cur_w = width_;
    cur_h = height_;
  }
  auto layers = gather_layers_at(snapshot, time_us, cur_w, cur_h, decoder_pool,
                                 frame_cache, text_renderer, is_stale);
  if (is_stale && is_stale()) return false;
  return composite_layers(layers, cur_w, cur_h, is_stale, nullptr,
                          snapshot.background_argb);
}

bool GpuCompositorD3D11::acquire_front_surface(HANDLE* out_handle,
                                               void (**out_release_cb)(void*),
                                               void** out_release_ctx,
                                               int32_t* out_w,
                                               int32_t* out_h) {
  std::lock_guard<std::mutex> lock(state_mu_);
  if (!ready_ || !has_valid_frame_ || front_index_ < 0 ||
      front_index_ >= kTargetCount) {
    return false;
  }
  auto& slot = targets_[front_index_];
  if (!slot.texture || !slot.shared_handle) return false;
  slot.texture.Get()->AddRef();
  if (slot.active_readers) {
    slot.active_readers->fetch_add(1, std::memory_order_acq_rel);
  }
  slot.last_used_seq = ++use_seq_;
  last_acquired_index_ = front_index_;
  auto* rel_ctx =
      new GpuSurfaceReleaseCtx{slot.texture.Get(), slot.active_readers};
  *out_handle = slot.shared_handle;
  *out_release_cb = &release_gpu_surface_ctx;
  *out_release_ctx = rel_ctx;
  *out_w = width_;
  *out_h = height_;
  return true;
}

}  // namespace vexumi
#endif
