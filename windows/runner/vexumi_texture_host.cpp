#include "vexumi_texture_host.h"

#include <flutter_texture_registrar.h>
#include <flutter_windows.h>

#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

#include "vexumi_engine.h"

namespace vexumi_win {
namespace {

struct TextureSlot {
  int64_t texture_id = -1;
  bool is_gpu = false;
  std::mutex cb_mu;
  VexEngineObtainGpuFrameFn gpu_cb = nullptr;
  VexEngineCopyPixelFrameFn pixel_cb = nullptr;
  void* engine_user_data = nullptr;
  FlutterDesktopGpuSurfaceDescriptor gpu_desc{};
  FlutterDesktopPixelBuffer pixel_buf{};
  std::vector<uint8_t> rgba_scratch;
};

struct HostState {
  std::mutex mu;
  FlutterDesktopTextureRegistrarRef registrar = nullptr;
  IDXGIAdapter* adapter = nullptr;
  std::unordered_map<int64_t, std::unique_ptr<TextureSlot>> slots;
};

HostState& GetGlobalState() {
  static HostState* instance = new HostState();
  return *instance;
}

const FlutterDesktopGpuSurfaceDescriptor* OnObtainGpuSurface(
    size_t width,
    size_t height,
    void* user_data) {
  auto* slot = static_cast<TextureSlot*>(user_data);
  if (!slot) return nullptr;
  std::lock_guard<std::mutex> lock(slot->cb_mu);
  if (!slot->gpu_cb || !slot->engine_user_data) return nullptr;
  const VexGpuFrame* frame = slot->gpu_cb(width, height, slot->engine_user_data);
  if (!frame || !frame->handle) return nullptr;

  slot->gpu_desc.struct_size = sizeof(FlutterDesktopGpuSurfaceDescriptor);
  slot->gpu_desc.handle = frame->handle;
  slot->gpu_desc.width = frame->width;
  slot->gpu_desc.height = frame->height;
  slot->gpu_desc.visible_width = frame->width;
  slot->gpu_desc.visible_height = frame->height;
  slot->gpu_desc.format = kFlutterDesktopPixelFormatBGRA8888;
  slot->gpu_desc.release_callback = frame->release_cb;
  slot->gpu_desc.release_context = frame->release_ctx;
  return &slot->gpu_desc;
}

const FlutterDesktopPixelBuffer* OnCopyPixelBuffer(size_t width,
                                                   size_t height,
                                                   void* user_data) {
  auto* slot = static_cast<TextureSlot*>(user_data);
  if (!slot) return nullptr;
  std::lock_guard<std::mutex> lock(slot->cb_mu);
  if (!slot->pixel_cb || !slot->engine_user_data) return nullptr;
  const VexPixelFrame* frame =
      slot->pixel_cb(width, height, slot->engine_user_data);
  if (!frame || !frame->bgra_data || frame->width == 0 || frame->height == 0) {
    return nullptr;
  }

  const size_t px_count = frame->width * frame->height;
  slot->rgba_scratch.resize(px_count * 4);
  const uint8_t* src = frame->bgra_data;
  uint8_t* dst = slot->rgba_scratch.data();
  for (size_t i = 0; i < px_count; ++i) {
    dst[i * 4 + 0] = src[i * 4 + 2];  // R
    dst[i * 4 + 1] = src[i * 4 + 1];  // G
    dst[i * 4 + 2] = src[i * 4 + 0];  // B
    dst[i * 4 + 3] = src[i * 4 + 3];  // A
  }

  if (frame->release_cb) {
    frame->release_cb(frame->release_ctx);
  }

  slot->pixel_buf.buffer = slot->rgba_scratch.data();
  slot->pixel_buf.width = frame->width;
  slot->pixel_buf.height = frame->height;
  slot->pixel_buf.release_callback = nullptr;
  slot->pixel_buf.release_context = nullptr;
  return &slot->pixel_buf;
}

int64_t HostRegisterGpuTexture(void* host_ctx,
                               VexEngineObtainGpuFrameFn cb,
                               void* engine_user_data) {
  auto* state = static_cast<HostState*>(host_ctx);
  if (!state || !cb) return -1;

  FlutterDesktopTextureRegistrarRef reg = nullptr;
  {
    std::lock_guard<std::mutex> lock(state->mu);
    reg = state->registrar;
  }
  if (!reg) return -1;

  auto slot = std::make_unique<TextureSlot>();
  slot->is_gpu = true;
  slot->gpu_cb = cb;
  slot->engine_user_data = engine_user_data;

  FlutterDesktopTextureInfo info{};
  info.type = kFlutterDesktopGpuSurfaceTexture;
  info.gpu_surface_config.struct_size =
      sizeof(FlutterDesktopGpuSurfaceTextureConfig);
  info.gpu_surface_config.type = kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle;
  info.gpu_surface_config.callback = &OnObtainGpuSurface;
  info.gpu_surface_config.user_data = slot.get();

  int64_t id =
      FlutterDesktopTextureRegistrarRegisterExternalTexture(reg, &info);
  if (id < 0) return -1;
  slot->texture_id = id;
  {
    std::lock_guard<std::mutex> lock(state->mu);
    state->slots[id] = std::move(slot);
  }
  return id;
}

int64_t HostRegisterPixelTexture(void* host_ctx,
                                 VexEngineCopyPixelFrameFn cb,
                                 void* engine_user_data) {
  auto* state = static_cast<HostState*>(host_ctx);
  if (!state || !cb) return -1;

  FlutterDesktopTextureRegistrarRef reg = nullptr;
  {
    std::lock_guard<std::mutex> lock(state->mu);
    reg = state->registrar;
  }
  if (!reg) return -1;

  auto slot = std::make_unique<TextureSlot>();
  slot->is_gpu = false;
  slot->pixel_cb = cb;
  slot->engine_user_data = engine_user_data;

  FlutterDesktopTextureInfo info{};
  info.type = kFlutterDesktopPixelBufferTexture;
  info.pixel_buffer_config.callback = &OnCopyPixelBuffer;
  info.pixel_buffer_config.user_data = slot.get();

  int64_t id =
      FlutterDesktopTextureRegistrarRegisterExternalTexture(reg, &info);
  if (id < 0) return -1;
  slot->texture_id = id;
  {
    std::lock_guard<std::mutex> lock(state->mu);
    state->slots[id] = std::move(slot);
  }
  return id;
}

struct EraseCtx {
  HostState* state;
  int64_t texture_id;
};

void OnUnregisterDone(void* user_data) {
  auto* ctx = static_cast<EraseCtx*>(user_data);
  if (ctx && ctx->state) {
    std::lock_guard<std::mutex> lock(ctx->state->mu);
    ctx->state->slots.erase(ctx->texture_id);
  }
  delete ctx;
}

void HostUnregisterTexture(void* host_ctx, int64_t texture_id) {
  auto* state = static_cast<HostState*>(host_ctx);
  if (!state || texture_id < 0) return;

  FlutterDesktopTextureRegistrarRef reg = nullptr;
  {
    std::lock_guard<std::mutex> lock(state->mu);
    reg = state->registrar;
    auto it = state->slots.find(texture_id);
    if (it != state->slots.end() && it->second) {
      std::lock_guard<std::mutex> cb_lock(it->second->cb_mu);
      it->second->gpu_cb = nullptr;
      it->second->pixel_cb = nullptr;
      it->second->engine_user_data = nullptr;
    }
  }
  if (!reg) return;

  auto* ctx = new EraseCtx{state, texture_id};
  FlutterDesktopTextureRegistrarUnregisterExternalTexture(
      reg, texture_id, &OnUnregisterDone, ctx);
}

bool HostMarkFrameAvailable(void* host_ctx, int64_t texture_id) {
  auto* state = static_cast<HostState*>(host_ctx);
  if (!state || texture_id < 0) return false;
  FlutterDesktopTextureRegistrarRef reg = nullptr;
  {
    std::lock_guard<std::mutex> lock(state->mu);
    reg = state->registrar;
  }
  if (!reg) return false;
  return FlutterDesktopTextureRegistrarMarkExternalTextureFrameAvailable(
      reg, texture_id);
}

}  // namespace

void AttachTextureHost(flutter::FlutterEngine* engine) {
  if (!engine) return;
  DetachTextureHost();

  auto* registrar_ref = engine->GetRegistrarForPlugin("vexumi_engine_host");
  if (!registrar_ref) return;
  auto tex_registrar =
      FlutterDesktopRegistrarGetTextureRegistrar(registrar_ref);
  if (!tex_registrar) return;

  HostState& state = GetGlobalState();
  {
    std::lock_guard<std::mutex> lock(state.mu);
    state.registrar = tex_registrar;
    engine->GetGraphicsAdapter(&state.adapter);
  }

  VexHostTextureCallbacks cbs{};
  cbs.host_context = &state;
  cbs.dxgi_adapter = state.adapter;
  cbs.register_gpu_texture = &HostRegisterGpuTexture;
  cbs.register_pixel_texture = &HostRegisterPixelTexture;
  cbs.unregister_texture = &HostUnregisterTexture;
  cbs.mark_frame_available = &HostMarkFrameAvailable;
  vex_set_global_texture_host(&cbs);
}

void DetachTextureHost() {
  vex_clear_global_texture_host();
  HostState& state = GetGlobalState();
  std::lock_guard<std::mutex> lock(state.mu);
  state.registrar = nullptr;
  state.slots.clear();
  if (state.adapter) {
    state.adapter->Release();
    state.adapter = nullptr;
  }
}

}  // namespace vexumi_win
