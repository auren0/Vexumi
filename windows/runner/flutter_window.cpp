#include "flutter_window.h"

#include <flutter_windows.h>
#include <shellapi.h>

#include <optional>
#include <string>
#include <variant>
#include <vector>

#include <flutter/method_result_functions.h>

#include "flutter/generated_plugin_registrant.h"
#include "vexumi_texture_host.h"

namespace {

std::string WideToUtf8(const std::wstring& wstr) {
  if (wstr.empty()) return {};
  int size_needed = WideCharToMultiByte(CP_UTF8, 0, wstr.data(),
                                        static_cast<int>(wstr.size()), nullptr,
                                        0, nullptr, nullptr);
  if (size_needed <= 0) return {};
  std::string result(size_needed, 0);
  WideCharToMultiByte(CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()),
                      result.data(), size_needed, nullptr, nullptr);
  return result;
}

std::vector<std::string> ExtractPathsFromHdrop(HDROP hdrop) {
  std::vector<std::string> paths;
  UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
  for (UINT i = 0; i < count; ++i) {
    UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
    if (len == 0) continue;
    std::wstring buf(len + 1, L'\0');
    DragQueryFileW(hdrop, i, buf.data(), len + 1);
    buf.resize(len);
    std::string utf8 = WideToUtf8(buf);
    if (!utf8.empty()) {
      paths.push_back(std::move(utf8));
    }
  }
  return paths;
}

std::vector<std::string> ExtractPathsFromDataObject(IDataObject* data_obj) {
  std::vector<std::string> paths;
  if (!data_obj) return paths;
  FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  STGMEDIUM stg = {};
  if (SUCCEEDED(data_obj->GetData(&fmt, &stg))) {
    HDROP hdrop = static_cast<HDROP>(GlobalLock(stg.hGlobal));
    if (hdrop) {
      paths = ExtractPathsFromHdrop(hdrop);
      GlobalUnlock(stg.hGlobal);
    }
    ReleaseStgMedium(&stg);
  }
  return paths;
}

void ScreenPointToLogical(HWND hwnd, POINT screen_pt, double* out_x,
                          double* out_y) {
  POINT client_pt = screen_pt;
  ScreenToClient(hwnd, &client_pt);
  UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
  double scale = dpi > 0 ? (static_cast<double>(dpi) / 96.0) : 1.0;
  *out_x = static_cast<double>(client_pt.x) / scale;
  *out_y = static_cast<double>(client_pt.y) / scale;
}

}  // namespace

class VexumiDropTarget : public IDropTarget {
 public:
  VexumiDropTarget(
      HWND hwnd,
      flutter::MethodChannel<flutter::EncodableValue>* channel)
      : ref_count_(1), hwnd_(hwnd), channel_(channel), has_files_(false) {}

  virtual ~VexumiDropTarget() = default;

  void Detach() { channel_ = nullptr; }

  // IUnknown
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppvObject) override {
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppvObject = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppvObject = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return InterlockedIncrement(&ref_count_);
  }

  ULONG STDMETHODCALLTYPE Release() override {
    ULONG count = InterlockedDecrement(&ref_count_);
    if (count == 0) {
      delete this;
    }
    return count;
  }

  // IDropTarget
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* pDataObj,
                                      DWORD /*grfKeyState*/,
                                      POINTL pt,
                                      DWORD* pdwEffect) override {
    auto paths = ExtractPathsFromDataObject(pDataObj);
    has_files_ = !paths.empty();
    if (has_files_ && channel_) {
      double lx = 0, ly = 0;
      ScreenPointToLogical(hwnd_, {pt.x, pt.y}, &lx, &ly);
      flutter::EncodableList list;
      for (const auto& p : paths) {
        list.emplace_back(p);
      }
      flutter::EncodableMap args = {
          {flutter::EncodableValue("paths"), flutter::EncodableValue(list)},
          {flutter::EncodableValue("x"), flutter::EncodableValue(lx)},
          {flutter::EncodableValue("y"), flutter::EncodableValue(ly)},
      };
      channel_->InvokeMethod("dragEnter",
                             std::make_unique<flutter::EncodableValue>(args));
    }
    *pdwEffect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD /*grfKeyState*/,
                                     POINTL pt,
                                     DWORD* pdwEffect) override {
    if (has_files_ && channel_) {
      double lx = 0, ly = 0;
      ScreenPointToLogical(hwnd_, {pt.x, pt.y}, &lx, &ly);
      flutter::EncodableMap args = {
          {flutter::EncodableValue("x"), flutter::EncodableValue(lx)},
          {flutter::EncodableValue("y"), flutter::EncodableValue(ly)},
      };
      channel_->InvokeMethod("dragOver",
                             std::make_unique<flutter::EncodableValue>(args));
    }
    *pdwEffect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    has_files_ = false;
    if (channel_) {
      channel_->InvokeMethod("dragLeave", nullptr);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* pDataObj,
                                 DWORD /*grfKeyState*/,
                                 POINTL pt,
                                 DWORD* pdwEffect) override {
    auto paths = ExtractPathsFromDataObject(pDataObj);
    has_files_ = false;
    if (!paths.empty() && channel_) {
      double lx = 0, ly = 0;
      ScreenPointToLogical(hwnd_, {pt.x, pt.y}, &lx, &ly);
      flutter::EncodableList list;
      for (const auto& p : paths) {
        list.emplace_back(p);
      }
      flutter::EncodableMap args = {
          {flutter::EncodableValue("paths"), flutter::EncodableValue(list)},
          {flutter::EncodableValue("x"), flutter::EncodableValue(lx)},
          {flutter::EncodableValue("y"), flutter::EncodableValue(ly)},
      };
      channel_->InvokeMethod("drop",
                             std::make_unique<flutter::EncodableValue>(args));
      *pdwEffect = DROPEFFECT_COPY;
    } else {
      *pdwEffect = DROPEFFECT_NONE;
    }
    return S_OK;
  }

 private:
  LONG ref_count_;
  HWND hwnd_;
  flutter::MethodChannel<flutter::EncodableValue>* channel_;
  bool has_files_;
};

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  OleInitialize(nullptr);

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  vexumi_win::AttachTextureHost(flutter_controller_->engine());

  child_hwnd_ = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(child_hwnd_);

  drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "vexumi/window_drop",
          &flutter::StandardMethodCodec::GetInstance());

  lifecycle_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "vexumi/window_lifecycle",
          &flutter::StandardMethodCodec::GetInstance());
  // Taskbar attention for publication jobs that need the user. The button
  // flashes until the window is activated; nothing runs in the background.
  lifecycle_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "flashTaskbar") {
          result->NotImplemented();
          return;
        }
        HWND window = GetHandle();
        bool flashed = false;
        if (window && GetForegroundWindow() != window) {
          FLASHWINFO info = {};
          info.cbSize = sizeof(info);
          info.hwnd = window;
          info.dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG;
          FlashWindowEx(&info);
          flashed = true;
        }
        result->Success(flutter::EncodableValue(flashed));
      });

  drop_target_ = new VexumiDropTarget(GetHandle(), drop_channel_.get());
  RevokeDragDrop(GetHandle());
  RegisterDragDrop(GetHandle(), drop_target_);
  if (child_hwnd_) {
    RevokeDragDrop(child_hwnd_);
    RegisterDragDrop(child_hwnd_, drop_target_);
  }
  DragAcceptFiles(GetHandle(), TRUE);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (child_hwnd_) {
    RevokeDragDrop(child_hwnd_);
    child_hwnd_ = nullptr;
  }
  if (GetHandle()) {
    RevokeDragDrop(GetHandle());
  }
  if (drop_target_) {
    drop_target_->Detach();
    drop_target_->Release();
    drop_target_ = nullptr;
  }
  drop_channel_.reset();
  lifecycle_channel_.reset();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }
  vexumi_win::DetachTextureHost();
  OleUninitialize();

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_CLOSE) {
    // Give Dart a chance to save the project and clear the crash marker before
    // the window is destroyed. The Dart side always answers so a failed save
    // still closes the app (the recovery marker is kept in that case).
    if (close_request_pending_) return 0;
    if (lifecycle_channel_) {
      close_request_pending_ = true;
      auto result =
          std::make_unique<flutter::MethodResultFunctions<flutter::EncodableValue>>(
              [this](const flutter::EncodableValue* value) {
                bool proceed = true;
                if (value && std::holds_alternative<bool>(*value)) {
                  proceed = std::get<bool>(*value);
                }
                close_request_pending_ = false;
                if (proceed && GetHandle()) DestroyWindow(GetHandle());
              },
              [this](const std::string&, const std::string&,
                     const flutter::EncodableValue*) {
                close_request_pending_ = false;
                if (GetHandle()) DestroyWindow(GetHandle());
              },
              [this]() {
                close_request_pending_ = false;
                if (GetHandle()) DestroyWindow(GetHandle());
              });
      lifecycle_channel_->InvokeMethod("requestClose", nullptr,
                                       std::move(result));
      return 0;
    }
  }

  if (message == WM_DROPFILES && drop_channel_) {
    HDROP hdrop = reinterpret_cast<HDROP>(wparam);
    POINT pt = {};
    DragQueryPoint(hdrop, &pt);
    UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
    double scale = dpi > 0 ? (static_cast<double>(dpi) / 96.0) : 1.0;
    double lx = static_cast<double>(pt.x) / scale;
    double ly = static_cast<double>(pt.y) / scale;
    auto paths = ExtractPathsFromHdrop(hdrop);
    DragFinish(hdrop);
    if (!paths.empty()) {
      flutter::EncodableList list;
      for (const auto& p : paths) {
        list.emplace_back(p);
      }
      flutter::EncodableMap args = {
          {flutter::EncodableValue("paths"), flutter::EncodableValue(list)},
          {flutter::EncodableValue("x"), flutter::EncodableValue(lx)},
          {flutter::EncodableValue("y"), flutter::EncodableValue(ly)},
      };
      drop_channel_->InvokeMethod(
          "drop", std::make_unique<flutter::EncodableValue>(args));
    }
    return 0;
  }

  // Scheduled publications re-check due times after sleep or a clock change.
  // Only a notification: default processing of these messages continues.
  if (lifecycle_channel_ &&
      (message == WM_TIMECHANGE ||
       (message == WM_POWERBROADCAST &&
        (wparam == PBT_APMSUSPEND || wparam == PBT_APMRESUMESUSPEND ||
         wparam == PBT_APMRESUMEAUTOMATIC)))) {
    const char* event = message == WM_TIMECHANGE ? "timeChanged"
                        : wparam == PBT_APMSUSPEND ? "suspend"
                                                   : "resume";
    lifecycle_channel_->InvokeMethod(
        "systemEvent",
        std::make_unique<flutter::EncodableValue>(std::string(event)));
  }

  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
