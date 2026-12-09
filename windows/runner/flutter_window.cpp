#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool compact_mode)
    : project_(project), compact_mode_(compact_mode) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  link_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "srb2al/links",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "srb2al/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "expandWindow") {
          if (!compact_mode_) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          compact_mode_ = false;
          HWND hwnd = GetHandle();
          if (hwnd != nullptr) {
            LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
            style |= (WS_THICKFRAME | WS_MAXIMIZEBOX);
            SetWindowLongPtrW(hwnd, GWL_STYLE, style);
            HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            MONITORINFO mi{};
            mi.cbSize = sizeof(mi);
            GetMonitorInfoW(mon, &mi);
            const int dpi =
                static_cast<int>(FlutterDesktopGetDpiForMonitor(mon));
            const int w = MulDiv(1280, dpi, 96);
            const int h = MulDiv(720, dpi, 96);
            const int work_w = mi.rcWork.right - mi.rcWork.left;
            const int work_h = mi.rcWork.bottom - mi.rcWork.top;
            const int x = mi.rcWork.left + (work_w > w ? (work_w - w) / 2 : 0);
            const int y = mi.rcWork.top + (work_h > h ? (work_h - h) / 2 : 0);
            SetWindowPos(hwnd, nullptr, x, y, w, h,
                         SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
          }
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
  if (compact_mode_) {
    HWND hwnd = GetHandle();
    if (hwnd != nullptr) {
      LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
      style &= ~(WS_THICKFRAME | WS_MAXIMIZEBOX);
      SetWindowLongPtrW(hwnd, GWL_STYLE, style);
      SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
    }
  }
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  window_channel_.reset();
  link_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_COPYDATA: {
      const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      constexpr ULONG_PTR kLinkCopyDataTag = 0x53524232;
      if (cds != nullptr && cds->dwData == kLinkCopyDataTag &&
          cds->lpData != nullptr && cds->cbData > 0 && cds->cbData <= 4096 &&
          link_channel_) {
        std::string url(static_cast<const char*>(cds->lpData), cds->cbData);
        link_channel_->InvokeMethod(
            "onLink", std::make_unique<flutter::EncodableValue>(std::move(url)));
        return TRUE;
      }
      break;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_GETMINMAXINFO: {
      const int dpi = static_cast<int>(FlutterDesktopGetDpiForMonitor(
          MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST)));
      auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
      if (compact_mode_) {
        constexpr int kCompactW = 560;
        constexpr int kCompactH = 540;
        const int cw = MulDiv(kCompactW, dpi, 96);
        const int ch = MulDiv(kCompactH, dpi, 96);
        info->ptMinTrackSize.x = cw;
        info->ptMinTrackSize.y = ch;
        info->ptMaxTrackSize.x = cw;
        info->ptMaxTrackSize.y = ch;
        return 0;
      }
      // Minimum window size in logical pixels, scaled for the monitor's DPI,
      // so the layout never gets squeezed to nothing.
      constexpr int kMinWidth = 960;
      constexpr int kMinHeight = 600;
      info->ptMinTrackSize.x = MulDiv(kMinWidth, dpi, 96);
      info->ptMinTrackSize.y = MulDiv(kMinHeight, dpi, 96);
      return 0;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
