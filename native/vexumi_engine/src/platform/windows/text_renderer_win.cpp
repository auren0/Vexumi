#include "core/text_renderer.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#if defined(_WIN32)
#include <d2d1.h>
#include <dwrite.h>
#include <wincodec.h>
#include <windows.h>
#include <wrl/client.h>

using Microsoft::WRL::ComPtr;
#endif

namespace vexumi {
namespace {

int active_word_index(const ClipTextData& t, int64_t local_us) {
  if (t.animation != "wordHighlight" || t.word_timings.empty()) return -1;
  for (size_t i = 0; i < t.word_timings.size(); ++i) {
    const auto& w = t.word_timings[i];
    if (local_us >= w.start_offset_us && local_us < w.end_offset_us) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

int entrance_anim_step(const ClipTextData& t, int64_t local_us) {
  if (t.animation != "fadeIn" && t.animation != "popUp" &&
      t.animation != "slideUp") {
    return 16;
  }
  constexpr int64_t kAnimDurationUs = 260000;
  if (local_us <= 0) return 0;
  if (local_us >= kAnimDurationUs) return 16;
  return static_cast<int>((local_us * 16) / kAnimDurationUs);
}

std::string make_cache_key(const ClipTextData& t, int32_t w, int32_t h,
                           int active_word, int anim_step) {
  char buf[640];
  std::snprintf(
      buf, sizeof(buf),
      "%dx%d|%s|%.2f|%08X|%d|%d|%08X|%.2f|%.2f|%d|%08X|%.2f|%s|%08X|%d|%d|",
      w, h, t.font_family.c_str(), t.font_size, t.color_argb,
      static_cast<int>(t.align), t.shadow_enabled ? 1 : 0,
      t.shadow_color_argb, t.shadow_offset_x, t.shadow_offset_y,
      t.stroke_enabled ? 1 : 0, t.stroke_color_argb, t.stroke_width,
      t.animation.c_str(), t.highlight_color_argb, active_word, anim_step);
  return std::string(buf) + t.content;
}

#if defined(_WIN32)
std::wstring utf8_to_wide(const std::string& utf8) {
  if (utf8.empty()) return {};
  int needed = MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                   static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return {};
  std::wstring out(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      out.data(), needed);
  return out;
}

D2D1_COLOR_F argb_to_d2d(uint32_t argb, float alpha_mul = 1.0f) {
  float a = (((argb >> 24) & 0xFF) / 255.0f) * std::clamp(alpha_mul, 0.0f, 1.0f);
  float r = ((argb >> 16) & 0xFF) / 255.0f;
  float g = ((argb >> 8) & 0xFF) / 255.0f;
  float b = (argb & 0xFF) / 255.0f;
  return D2D1::ColorF(r, g, b, a);
}
#endif

}  // namespace

void TextRenderer::clear_cache() {
  std::lock_guard<std::mutex> lock(mu_);
  cache_.clear();
  lru_.clear();
  current_bytes_ = 0;
}

void TextRenderer::set_budget_bytes(size_t max_cache_bytes) {
  std::lock_guard<std::mutex> lock(mu_);
  max_cache_bytes_ = max_cache_bytes;
  evict_if_needed_locked();
}

size_t TextRenderer::current_bytes() {
  std::lock_guard<std::mutex> lock(mu_);
  return current_bytes_;
}

size_t TextRenderer::entry_count() {
  std::lock_guard<std::mutex> lock(mu_);
  return cache_.size();
}

void TextRenderer::evict_if_needed_locked() {
  while (current_bytes_ > max_cache_bytes_ && !lru_.empty()) {
    // Keep the single newest frame if budget > 0 so a frame slightly above
    // budget (e.g. >4K canvas) still serves consecutive identical frames.
    if (max_cache_bytes_ > 0 && lru_.size() == 1) {
      break;
    }
    auto last = std::prev(lru_.end());
    current_bytes_ -= last->bytes;
    cache_.erase(last->key);
    lru_.pop_back();
  }
}

std::shared_ptr<const BgraFrame> TextRenderer::render(const ClipTextData& text,
                                                      int32_t canvas_width,
                                                      int32_t canvas_height,
                                                      int64_t local_us) {
  if (text.content.empty() || canvas_width <= 0 || canvas_height <= 0) {
    return nullptr;
  }
  const int active = active_word_index(text, local_us);
  const int anim_step = entrance_anim_step(text, local_us);
  const std::string key =
      make_cache_key(text, canvas_width, canvas_height, active, anim_step);
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = cache_.find(key);
    if (it != cache_.end()) {
      lru_.splice(lru_.begin(), lru_, it->second);
      return it->second->frame;
    }
  }
  auto frame = rasterize_impl(text, canvas_width, canvas_height, local_us);
  if (frame) {
    const size_t bytes = frame->byte_size();
    std::lock_guard<std::mutex> lock(mu_);
    if (max_cache_bytes_ > 0) {
      auto existing = cache_.find(key);
      if (existing != cache_.end()) {
        current_bytes_ -= existing->second->bytes;
        lru_.erase(existing->second);
        cache_.erase(existing);
      }
      lru_.push_front(CacheEntry{key, frame, bytes});
      cache_[key] = lru_.begin();
      current_bytes_ += bytes;
      evict_if_needed_locked();
    }
  }
  return frame;
}

std::shared_ptr<const BgraFrame> TextRenderer::rasterize_impl(
    const ClipTextData& text,
    int32_t canvas_width,
    int32_t canvas_height,
    int64_t local_us) {
#if defined(_WIN32)
  HRESULT co_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  const bool should_uninit = SUCCEEDED(co_hr);

  std::shared_ptr<BgraFrame> result;
  {
    ComPtr<IWICImagingFactory> wic_factory;
    ComPtr<ID2D1Factory> d2d_factory;
    ComPtr<IDWriteFactory> dw_factory;

    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&wic_factory)))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }
    if (FAILED(D2D1CreateFactory(D2D1_FACTORY_TYPE_MULTI_THREADED,
                                 IID_PPV_ARGS(&d2d_factory)))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }
    if (FAILED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED,
                                   __uuidof(IDWriteFactory),
                                   reinterpret_cast<IUnknown**>(
                                       dw_factory.GetAddressOf())))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }

    const int anim_step = entrance_anim_step(text, local_us);
    const float anim_t = std::clamp(static_cast<float>(anim_step) / 16.0f, 0.0f, 1.0f);
    float alpha_mul = 1.0f;
    float font_scale = 1.0f;
    float y_anim_offset = 0.0f;
    if (text.animation == "fadeIn") {
      alpha_mul = anim_t;
    } else if (text.animation == "popUp") {
      alpha_mul = std::min(1.0f, anim_t * 1.45f);
      const float inv = 1.0f - anim_t;
      font_scale = 1.0f - inv * inv * 0.22f;
    } else if (text.animation == "slideUp") {
      alpha_mul = std::min(1.0f, anim_t * 1.4f);
      const float inv = 1.0f - anim_t;
      y_anim_offset = inv * inv * 26.0f;
    }

    const float scale = static_cast<float>(canvas_height) / 1080.0f;
    const float font_px =
        std::max(8.0f, static_cast<float>(text.font_size) * scale * font_scale);
    const std::wstring w_font = utf8_to_wide(
        text.font_family.empty() ? std::string("Segoe UI") : text.font_family);
    const std::wstring w_text = utf8_to_wide(text.content);

    ComPtr<IDWriteTextFormat> text_fmt;
    if (FAILED(dw_factory->CreateTextFormat(
            w_font.c_str(), nullptr, DWRITE_FONT_WEIGHT_BOLD,
            DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, font_px,
            L"", &text_fmt))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }

    DWRITE_TEXT_ALIGNMENT dw_align = DWRITE_TEXT_ALIGNMENT_CENTER;
    if (text.align == TextAlignMode::Left) dw_align = DWRITE_TEXT_ALIGNMENT_LEADING;
    if (text.align == TextAlignMode::Right) dw_align = DWRITE_TEXT_ALIGNMENT_TRAILING;
    text_fmt->SetTextAlignment(dw_align);
    text_fmt->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);

    const float max_w = static_cast<float>(canvas_width) * 0.92f;
    const float max_h = static_cast<float>(canvas_height) * 0.92f;
    ComPtr<IDWriteTextLayout> layout;
    if (FAILED(dw_factory->CreateTextLayout(
            w_text.c_str(), static_cast<UINT32>(w_text.size()), text_fmt.Get(),
            max_w, max_h, &layout))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }

    ComPtr<IWICBitmap> wic_bmp;
    if (FAILED(wic_factory->CreateBitmap(
            static_cast<UINT>(canvas_width), static_cast<UINT>(canvas_height),
            GUID_WICPixelFormat32bppPBGRA, WICBitmapCacheOnLoad, &wic_bmp))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }

    D2D1_RENDER_TARGET_PROPERTIES rt_props = D2D1::RenderTargetProperties(
        D2D1_RENDER_TARGET_TYPE_SOFTWARE,
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,
                          D2D1_ALPHA_MODE_PREMULTIPLIED));
    ComPtr<ID2D1RenderTarget> rt;
    if (FAILED(d2d_factory->CreateWicBitmapRenderTarget(
            wic_bmp.Get(), rt_props, &rt))) {
      if (should_uninit) CoUninitialize();
      return nullptr;
    }

    rt->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    rt->BeginDraw();
    rt->Clear(D2D1::ColorF(0, 0, 0, 0));

    const float origin_x = (static_cast<float>(canvas_width) - max_w) * 0.5f;
    const float origin_y =
        (static_cast<float>(canvas_height) - max_h) * 0.5f + y_anim_offset * scale;

    if (text.shadow_enabled) {
      ComPtr<ID2D1SolidColorBrush> shadow_brush;
      if (SUCCEEDED(rt->CreateSolidColorBrush(
              argb_to_d2d(text.shadow_color_argb, alpha_mul), &shadow_brush))) {
        const float sx = origin_x + static_cast<float>(text.shadow_offset_x) * scale;
        const float sy = origin_y + static_cast<float>(text.shadow_offset_y) * scale;
        rt->DrawTextLayout(D2D1::Point2F(sx, sy), layout.Get(),
                           shadow_brush.Get(), D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
      }
    }

    // Stroke outline: draw the layout behind the fill in several directions.
    if (text.stroke_enabled && text.stroke_width > 0.0) {
      ComPtr<ID2D1SolidColorBrush> stroke_brush;
      if (SUCCEEDED(rt->CreateSolidColorBrush(
              argb_to_d2d(text.stroke_color_argb, alpha_mul), &stroke_brush))) {
        const float r = std::max(0.5f, static_cast<float>(text.stroke_width) * scale);
        const float dirs[8][2] = {{-1, 0}, {1, 0}, {0, -1}, {0, 1},
                                  {-0.7f, -0.7f}, {0.7f, -0.7f},
                                  {-0.7f, 0.7f}, {0.7f, 0.7f}};
        for (const auto& d : dirs) {
          rt->DrawTextLayout(
              D2D1::Point2F(origin_x + d[0] * r, origin_y + d[1] * r),
              layout.Get(), stroke_brush.Get(),
              D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
        }
      }
    }

    // Active-word highlight from real word timings.
    ComPtr<ID2D1SolidColorBrush> highlight_brush;
    if (text.animation == "wordHighlight") {
      const int active = active_word_index(text, local_us);
      if (active >= 0 &&
          SUCCEEDED(rt->CreateSolidColorBrush(
              argb_to_d2d(text.highlight_color_argb, alpha_mul), &highlight_brush))) {
        const std::wstring w_word =
            utf8_to_wide(text.word_timings[static_cast<size_t>(active)].word);
        if (!w_word.empty()) {
          // Walk occurrences in order so repeated words highlight the correct
          // position in the subtitle line.
          size_t pos = 0;
          for (int k = 0; k <= active; ++k) {
            pos = w_text.find(w_word, pos);
            if (pos == std::wstring::npos) break;
            if (k < active) pos += w_word.size();
          }
          if (pos != std::wstring::npos) {
            layout->SetDrawingEffect(
                highlight_brush.Get(),
                DWRITE_TEXT_RANGE{static_cast<UINT32>(pos),
                                  static_cast<UINT32>(w_word.size())});
          }
        }
      }
    }

    ComPtr<ID2D1SolidColorBrush> text_brush;
    if (SUCCEEDED(rt->CreateSolidColorBrush(
            argb_to_d2d(text.color_argb, alpha_mul), &text_brush))) {
      rt->DrawTextLayout(D2D1::Point2F(origin_x, origin_y), layout.Get(),
                         text_brush.Get(), D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT);
    }

    if (SUCCEEDED(rt->EndDraw())) {
      ComPtr<IWICBitmapLock> lock;
      WICRect rc{0, 0, canvas_width, canvas_height};
      if (SUCCEEDED(wic_bmp->Lock(&rc, WICBitmapLockRead, &lock))) {
        UINT buf_size = 0;
        UINT stride = 0;
        BYTE* ptr = nullptr;
        if (SUCCEEDED(lock->GetStride(&stride)) &&
            SUCCEEDED(lock->GetDataPointer(&buf_size, &ptr)) && ptr) {
          auto frame = std::make_shared<BgraFrame>();
          frame->width = canvas_width;
          frame->height = canvas_height;
          frame->pts_us = 0;
          frame->pixels.resize(static_cast<size_t>(canvas_width) *
                               static_cast<size_t>(canvas_height) * 4);
          for (int32_t y = 0; y < canvas_height; ++y) {
            const uint32_t* src32 = reinterpret_cast<const uint32_t*>(
                ptr + static_cast<size_t>(y) * stride);
            uint32_t* dst32 = reinterpret_cast<uint32_t*>(
                frame->pixels.data() +
                static_cast<size_t>(y) * canvas_width * 4);
            for (int32_t x = 0; x < canvas_width; ++x) {
              const uint32_t px = src32[x];
              const uint32_t a = px >> 24;
              if (a == 0 || a == 255) {
                dst32[x] = px;
                continue;
              }
              // Un-premultiply PBGRA -> straight BGRA for unified compositor pipeline
              const uint32_t b = std::min<uint32_t>(255, ((px & 0xFF) * 255) / a);
              const uint32_t g = std::min<uint32_t>(255, (((px >> 8) & 0xFF) * 255) / a);
              const uint32_t r = std::min<uint32_t>(255, (((px >> 16) & 0xFF) * 255) / a);
              dst32[x] = b | (g << 8) | (r << 16) | (a << 24);
            }
          }
          result = std::move(frame);
        }
      }
    }
  }
  if (should_uninit) CoUninitialize();
  return result;
#else
  (void)text;
  (void)canvas_width;
  (void)canvas_height;
  return nullptr;
#endif
}

}  // namespace vexumi
