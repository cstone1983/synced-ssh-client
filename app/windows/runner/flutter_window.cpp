#include "flutter_window.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <wtsapi32.h>

#include <cstdint>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "desktop.h"
#include "flutter/generated_plugin_registrant.h"

namespace {

// Posted by the key-generation thread. lparam owns a FinishedKey.
constexpr UINT kKeyFinished = WM_APP + 1;

// Smallest usable window, in pixels at 100% scaling.
constexpr int kMinWidth = 420, kMinHeight = 480;

struct FinishedKey {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  desktop::RsaKey key;
};

void Wipe(std::vector<uint8_t>& v) {
  if (!v.empty()) {
    SecureZeroMemory(v.data(), v.size());
  }
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  desktop::RestorePlacement(GetHandle());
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
  const HWND view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view);
  SetWindowSubclass(view, ViewProc, 0, reinterpret_cast<DWORD_PTR>(this));

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "sshsync/platform",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });

  // WM_WTSSESSION_CHANGE tells us when this Windows session locks.
  session_notifications_ =
      WTSRegisterSessionNotification(GetHandle(), NOTIFY_FOR_THIS_SESSION);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    desktop::ShowRestored(GetHandle());
    shown_ = true;
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "idleSeconds") {
    LASTINPUTINFO info{};
    info.cbSize = sizeof(info);
    if (!GetLastInputInfo(&info)) {
      result->Error("unavailable", "GetLastInputInfo failed");
      return;
    }
    // Both are 32-bit tick counts; unsigned subtraction survives the
    // 49-day wrap.
    const DWORD idle_ms = GetTickCount() - info.dwTime;
    result->Success(
        flutter::EncodableValue(static_cast<int64_t>(idle_ms / 1000)));
    return;
  }
  if (method == "copySensitive") {
    const auto* text = std::get_if<std::string>(call.arguments());
    if (text != nullptr && desktop::CopySensitive(GetHandle(), *text)) {
      result->Success();
    } else {
      result->Error("unavailable", "The clipboard is in use");
    }
    return;
  }
  if (method == "clearClipboard") {
    result->Success(
        flutter::EncodableValue(desktop::ClearClipboard(GetHandle())));
    return;
  }
  if (method == "setDarkTitleBar") {
    const auto* dark = std::get_if<bool>(call.arguments());
    if (dark != nullptr) {
      dark_title_bar_ = *dark;
      ApplyTitleBar();
    }
    result->Success();
    return;
  }
  if (method == "generateRsa") {
    const auto* bits = std::get_if<int32_t>(call.arguments());
    if (bits == nullptr || *bits < 2048 || *bits > 8192) {
      result->Error("bad_arguments", "Unsupported key size");
      return;
    }
    // The reply has to go out from this thread, so the worker posts it back.
    auto* finished = new FinishedKey{std::move(result), {}};
    std::thread([finished, size = static_cast<ULONG>(*bits),
                 window = GetHandle()]() {
      finished->key = desktop::GenerateRsa(size);
      if (!PostMessage(window, kKeyFinished, 0,
                       reinterpret_cast<LPARAM>(finished))) {
        // The window is gone, and with it anyone to answer.
        Wipe(finished->key.d);
        Wipe(finished->key.p);
        Wipe(finished->key.q);
        (void)finished->result.release();
        delete finished;
      }
    }).detach();
    return;
  }
  result->NotImplemented();
}

// The keyboard messages go to the Flutter view, not to this window. Flutter
// reports a dead key (' on US-International, ^ on German) as if it had typed
// its accent; tell the terminal first, so it waits for the finished letter.
LRESULT CALLBACK FlutterWindow::ViewProc(HWND view, UINT message, WPARAM wparam,
                                         LPARAM lparam, UINT_PTR id,
                                         DWORD_PTR self) {
  if (message == WM_DEADCHAR || message == WM_SYSDEADCHAR) {
    auto* window = reinterpret_cast<FlutterWindow*>(self);
    if (window->channel_) {
      window->channel_->InvokeMethod("deadKey", nullptr);
    }
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(view, ViewProc, id);
  }
  return DefSubclassProc(view, message, wparam, lparam);
}

void FlutterWindow::ApplyTitleBar() {
  if (!dark_title_bar_) {
    return;
  }
  const BOOL dark = *dark_title_bar_ ? TRUE : FALSE;
  // 20 is DWMWA_USE_IMMERSIVE_DARK_MODE; see win32_window.cpp.
  DwmSetWindowAttribute(GetHandle(), 20, &dark, sizeof(dark));
}

void FlutterWindow::OnDestroy() {
  if (session_notifications_) {
    WTSUnRegisterSessionNotification(GetHandle());
    session_notifications_ = false;
  }
  channel_ = nullptr;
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
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_GETMINMAXINFO: {
      const double scale = GetDpiForWindow(hwnd) / 96.0;
      auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
      info->ptMinTrackSize.x = static_cast<LONG>(kMinWidth * scale);
      info->ptMinTrackSize.y = static_cast<LONG>(kMinHeight * scale);
      return 0;
    }
    case WM_EXITSIZEMOVE:
      if (shown_) {
        desktop::SavePlacement(hwnd);
      }
      break;
    case WM_SIZE:
      // Maximized or restored from the title bar or keyboard. Dragging the
      // edge ends in WM_EXITSIZEMOVE instead.
      if (shown_ && wparam != SIZE_MINIMIZED) {
        desktop::SavePlacement(hwnd);
      }
      break;
    case WM_DESTROY:
      if (shown_) {
        desktop::SavePlacement(hwnd);
      }
      break;
    case WM_ENDSESSION:
      // Windows is signing out or shutting down, or the installer asked the
      // app to close so it can replace the files.
      if (wparam) {
        DestroyWindow(hwnd);
        return 0;
      }
      break;
    case WM_DWMCOLORIZATIONCOLORCHANGED:
      if (dark_title_bar_) {
        ApplyTitleBar();
        return 0;
      }
      break;
    case kKeyFinished: {
      std::unique_ptr<FinishedKey> done(reinterpret_cast<FinishedKey*>(lparam));
      if (done->key.ok) {
        using flutter::EncodableValue;
        done->result->Success(EncodableValue(flutter::EncodableMap{
            {EncodableValue("n"), EncodableValue(done->key.n)},
            {EncodableValue("e"), EncodableValue(done->key.e)},
            {EncodableValue("d"), EncodableValue(done->key.d)},
            {EncodableValue("p"), EncodableValue(done->key.p)},
            {EncodableValue("q"), EncodableValue(done->key.q)},
        }));
      } else {
        done->result->Error("failed", "Windows could not make the key");
      }
      Wipe(done->key.d);
      Wipe(done->key.p);
      Wipe(done->key.q);
      return 0;
    }
    case WM_WTSSESSION_CHANGE:
      if (wparam == WTS_SESSION_LOCK && channel_) {
        channel_->InvokeMethod("sessionLocked", nullptr);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
