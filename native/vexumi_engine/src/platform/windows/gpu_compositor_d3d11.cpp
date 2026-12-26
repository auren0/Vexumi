#include "platform/windows/gpu_compositor_d3d11.hpp"

#if defined(_WIN32)
#include <d3dcompiler.h>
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
    c = srcTex.Sample(linearSamp, uv);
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
  return float4(rgb, a);
}
)";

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
    using_fence_sync_ = false;
    has_valid_frame_ = false;
    width_ = 0;
    height_ = 0;
    front_index_ = 0;
    last_acquired_index_ = -1;
    use_seq_ = 0;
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
  upload_srv_.Reset();
  upload_tex_.Reset();
  upload_w_ = 0;
  upload_h_ = 0;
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

bool GpuCompositorD3D11::compile_shaders() {
  ComPtr<ID3DBlob> vs_blob, ps_blob, err_blob;
  if (FAILED(D3DCompile(kHlslShader, std::strlen(kHlslShader), "vexumi.hlsl",
                        nullptr, nullptr, "VSMain", "vs_4_0", 0, 0, &vs_blob,
                        &err_blob))) {
    return false;
  }
  if (FAILED(D3DCompile(kHlslShader, std::strlen(kHlslShader), "vexumi.hlsl",
                        nullptr, nullptr, "PSMain", "ps_4_0", 0, 0, &ps_blob,
                        &err_blob))) {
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
  {
    std::lock_guard<std::mutex> state_lock(state_mu_);
    if (width == width_ && height == height_ && ready_) return true;
  }
  if (!device_) return false;
  RenderTargetSlot new_targets[kTargetCount];
  if (!allocate_targets(width, height, new_targets)) return false;

  std::lock_guard<std::mutex> state_lock(state_mu_);
  for (int i = 0; i < kTargetCount; ++i) {
    targets_[i] = std::move(new_targets[i]);
  }
  width_ = width;
  height_ = height;
  front_index_ = 0;
  last_acquired_index_ = -1;
  has_valid_frame_ = false;
  return true;
}

bool GpuCompositorD3D11::ensure_upload_texture(int32_t w, int32_t h) {
  if (upload_tex_ && upload_w_ == w && upload_h_ == h) return true;
  upload_srv_.Reset();
  upload_tex_.Reset();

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

  if (FAILED(device_->CreateTexture2D(&td, nullptr, &upload_tex_))) {
    return false;
  }
  if (FAILED(device_->CreateShaderResourceView(upload_tex_.Get(), nullptr,
                                               &upload_srv_))) {
    return false;
  }
  upload_w_ = w;
  upload_h_ = h;
  return true;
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

  const float clear_color[4] = {
      ((background_argb >> 16) & 0xFF) / 255.0f,
      ((background_argb >> 8) & 0xFF) / 255.0f,
      (background_argb & 0xFF) / 255.0f, 1.0f};
  ctx_->ClearRenderTargetView(rt_view.Get(), clear_color);

  D3D11_VIEWPORT vp{};
  vp.Width = static_cast<float>(target_width);
  vp.Height = static_cast<float>(target_height);
  vp.MaxDepth = 1.0f;
  ctx_->RSSetViewports(1, &vp);
  ID3D11RenderTargetView* rtvs[1] = {rt_view.Get()};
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

  std::shared_ptr<const BgraFrame> uploaded;
  for (const auto& layer : layers) {
    const TimelineClip& clip = *layer.clip;
    const auto frame = clip.placement.enabled ? blur_layer_source(layer)
                                              : layer.source_frame;
    const BgraFrame& src = *frame;
    if (src.width <= 0 || src.height <= 0) continue;

    if (uploaded != frame) {
      if (!ensure_upload_texture(src.width, src.height)) continue;
      D3D11_MAPPED_SUBRESOURCE mapped{};
      if (FAILED(ctx_->Map(upload_tex_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0,
                           &mapped))) {
        uploaded.reset();
        continue;
      }
      const size_t row_bytes = static_cast<size_t>(src.width) * 4;
      for (int32_t y = 0; y < src.height; ++y) {
        std::memcpy(static_cast<uint8_t*>(mapped.pData) +
                        static_cast<size_t>(y) * mapped.RowPitch,
                    src.pixels.data() + static_cast<size_t>(y) * row_bytes,
                    row_bytes);
      }
      ctx_->Unmap(upload_tex_.Get(), 0);
      uploaded = frame;
    }

    const auto geometry = resolve_layer_geometry(layer, target_width, target_height);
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
    cb_data.misc[2] = clip.placement.enabled ? 0.0f : static_cast<float>(
        clip.effects.blur_radius * (static_cast<double>(src.height) / 1080.0));
    cb_data.misc[3] = static_cast<float>(src.width);
    cb_data.tex_info[0] = static_cast<float>(src.height);
    cb_data.tex_info[1] = clip.placement.enabled ? 1.0f : 0.0f;

    D3D11_MAPPED_SUBRESOURCE cb_map{};
    if (SUCCEEDED(ctx_->Map(cb_.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cb_map))) {
      std::memcpy(cb_map.pData, &cb_data, sizeof(cb_data));
      ctx_->Unmap(cb_.Get(), 0);
    }

    ID3D11Buffer* cbs[1] = {cb_.Get()};
    ctx_->VSSetConstantBuffers(0, 1, cbs);
    ctx_->PSSetConstantBuffers(0, 1, cbs);
    ID3D11ShaderResourceView* srvs[1] = {upload_srv_.Get()};
    ctx_->PSSetShaderResources(0, 1, srvs);
    ctx_->Draw(4, 0);
  }

  ID3D11ShaderResourceView* null_srv[1] = {nullptr};
  ctx_->PSSetShaderResources(0, 1, null_srv);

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
