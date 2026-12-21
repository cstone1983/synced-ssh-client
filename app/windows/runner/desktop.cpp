#include "desktop.h"

#include <bcrypt.h>
#include <flutter_windows.h>

#include <algorithm>
#include <cstring>

namespace desktop {

const wchar_t kRunningMutex[] = L"dev.sshsync.sshsync.app";

namespace {

constexpr const wchar_t kRegKey[] = L"Software\\dev.sshsync\\sshsync";
constexpr const wchar_t kPlacementValue[] = L"WindowPlacement";

// First-run window size, in pixels at 100% scaling.
constexpr LONG kDefaultWidth = 1280, kDefaultHeight = 800;
constexpr LONG kSmallestSaved = 200;

struct SavedPlacement {
  DWORD version;
  RECT normal;
  DWORD maximized;
};
constexpr DWORD kPlacementVersion = 1;

bool g_maximized = false;

bool BringToFront(const wchar_t* window_class) {
  HWND window = ::FindWindowW(window_class, nullptr);
  if (window == nullptr) {
    return false;
  }
  if (::IsIconic(window)) {
    ::ShowWindow(window, SW_RESTORE);
  }
  ::SetForegroundWindow(window);
  return true;
}

bool ReadPlacement(SavedPlacement* out) {
  DWORD size = sizeof(*out);
  if (::RegGetValueW(HKEY_CURRENT_USER, kRegKey, kPlacementValue,
                     RRF_RT_REG_BINARY, nullptr, out,
                     &size) != ERROR_SUCCESS) {
    return false;
  }
  return size == sizeof(*out) && out->version == kPlacementVersion &&
         out->normal.right - out->normal.left >= kSmallestSaved &&
         out->normal.bottom - out->normal.top >= kSmallestSaved;
}

// Opens the clipboard, waiting a moment if another program has it.
bool OpenClipboardPatiently(HWND owner) {
  for (int i = 0; i < 10; i++) {
    if (::OpenClipboard(owner)) {
      return true;
    }
    ::Sleep(20);
  }
  return false;
}

bool SetClipboardBytes(UINT format, const void* data, size_t size) {
  HGLOBAL memory = ::GlobalAlloc(GMEM_MOVEABLE, size);
  if (memory == nullptr) {
    return false;
  }
  void* target = ::GlobalLock(memory);
  if (target == nullptr) {
    ::GlobalFree(memory);
    return false;
  }
  std::memcpy(target, data, size);
  ::GlobalUnlock(memory);
  if (::SetClipboardData(format, memory) == nullptr) {
    ::GlobalFree(memory);
    return false;
  }
  return true;  // The clipboard owns the memory now.
}

}  // namespace

bool ClaimSingleInstance(const wchar_t* window_class) {
  // Held until the process ends; never closed on purpose.
  static HANDLE mutex = nullptr;
  // A copy without a window is just starting or just closing. Wait for it to
  // settle one way or the other, up to ten seconds.
  for (int i = 0; i < 50; i++) {
    mutex = ::CreateMutexW(nullptr, FALSE, kRunningMutex);
    if (mutex == nullptr || ::GetLastError() != ERROR_ALREADY_EXISTS) {
      return true;
    }
    if (BringToFront(window_class)) {
      return false;
    }
    ::CloseHandle(mutex);
    mutex = nullptr;
    ::Sleep(200);
  }
  return false;
}

void RestorePlacement(HWND window) {
  SavedPlacement saved{};
  if (ReadPlacement(&saved) &&
      ::MonitorFromRect(&saved.normal, MONITOR_DEFAULTTONULL) != nullptr) {
    WINDOWPLACEMENT placement{};
    placement.length = sizeof(placement);
    placement.showCmd = SW_HIDE;
    placement.rcNormalPosition = saved.normal;
    if (::SetWindowPlacement(window, &placement)) {
      g_maximized = saved.maximized != 0;
      return;
    }
  }
  HMONITOR monitor = ::MonitorFromWindow(window, MONITOR_DEFAULTTOPRIMARY);
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!::GetMonitorInfoW(monitor, &info)) {
    return;
  }
  const double scale = FlutterDesktopGetDpiForMonitor(monitor) / 96.0;
  const LONG area_width = info.rcWork.right - info.rcWork.left;
  const LONG area_height = info.rcWork.bottom - info.rcWork.top;
  const LONG width =
      std::min(static_cast<LONG>(kDefaultWidth * scale), area_width);
  const LONG height =
      std::min(static_cast<LONG>(kDefaultHeight * scale), area_height);
  ::SetWindowPos(window, nullptr, info.rcWork.left + (area_width - width) / 2,
                 info.rcWork.top + (area_height - height) / 2, width, height,
                 SWP_NOZORDER | SWP_NOACTIVATE);
}

void ShowRestored(HWND window) {
  ::ShowWindow(window, g_maximized ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
}

void SavePlacement(HWND window) {
  WINDOWPLACEMENT placement{};
  placement.length = sizeof(placement);
  if (!::GetWindowPlacement(window, &placement)) {
    return;
  }
  SavedPlacement saved{};
  saved.version = kPlacementVersion;
  saved.normal = placement.rcNormalPosition;
  saved.maximized = placement.showCmd == SW_SHOWMAXIMIZED ||
                    (placement.showCmd == SW_SHOWMINIMIZED &&
                     (placement.flags & WPF_RESTORETOMAXIMIZED) != 0);
  ::RegSetKeyValueW(HKEY_CURRENT_USER, kRegKey, kPlacementValue, REG_BINARY,
                    &saved, sizeof(saved));
}

bool CopySensitive(HWND owner, const std::string& text) {
  if (text.empty() || text.size() > 1 << 20) {
    return false;
  }
  const int length = static_cast<int>(text.size());
  const int wide_length =
      ::MultiByteToWideChar(CP_UTF8, 0, text.data(), length, nullptr, 0);
  if (wide_length <= 0) {
    return false;
  }
  std::wstring wide(static_cast<size_t>(wide_length), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(), length, wide.data(),
                        wide_length);
  bool ok = false;
  if (OpenClipboardPatiently(owner)) {
    ::EmptyClipboard();
    // The markers go first, so nothing can see the text without them. Any
    // data under the first name excludes the whole entry; the other two are
    // the documented DWORD switches for history and cloud sync.
    const DWORD no = 0;
    ok = SetClipboardBytes(::RegisterClipboardFormatW(
                               L"ExcludeClipboardContentFromMonitorProcessing"),
                           &no, sizeof(no)) &&
         SetClipboardBytes(
             ::RegisterClipboardFormatW(L"CanIncludeInClipboardHistory"), &no,
             sizeof(no)) &&
         SetClipboardBytes(
             ::RegisterClipboardFormatW(L"CanUploadToCloudClipboard"), &no,
             sizeof(no)) &&
         SetClipboardBytes(CF_UNICODETEXT, wide.c_str(),
                           (wide.size() + 1) * sizeof(wchar_t));
    if (!ok) {
      ::EmptyClipboard();
    }
    ::CloseClipboard();
  }
  ::SecureZeroMemory(wide.data(), wide.size() * sizeof(wchar_t));
  return ok;
}

bool ClearClipboard(HWND owner) {
  if (!OpenClipboardPatiently(owner)) {
    return false;
  }
  const bool ok = ::EmptyClipboard() != 0;
  ::CloseClipboard();
  return ok;
}

RsaKey GenerateRsa(ULONG bits) {
  RsaKey out;
  BCRYPT_ALG_HANDLE algorithm = nullptr;
  BCRYPT_KEY_HANDLE key = nullptr;
  std::vector<uint8_t> blob;
  ULONG size = 0;
  if (BCRYPT_SUCCESS(::BCryptOpenAlgorithmProvider(
          &algorithm, BCRYPT_RSA_ALGORITHM, nullptr, 0)) &&
      BCRYPT_SUCCESS(::BCryptGenerateKeyPair(algorithm, &key, bits, 0)) &&
      BCRYPT_SUCCESS(::BCryptFinalizeKeyPair(key, 0)) &&
      BCRYPT_SUCCESS(::BCryptExportKey(key, nullptr, BCRYPT_RSAFULLPRIVATE_BLOB,
                                       nullptr, 0, &size, 0))) {
    blob.resize(size);
    if (BCRYPT_SUCCESS(::BCryptExportKey(key, nullptr,
                                         BCRYPT_RSAFULLPRIVATE_BLOB,
                                         blob.data(), size, &size, 0)) &&
        size >= sizeof(BCRYPT_RSAKEY_BLOB)) {
      BCRYPT_RSAKEY_BLOB header{};
      std::memcpy(&header, blob.data(), sizeof(header));
      // header, e, n, p, q, dp, dq, q^-1 mod p, d; see BCRYPT_RSAKEY_BLOB.
      const size_t expected = sizeof(header) + header.cbPublicExp +
                              2 * static_cast<size_t>(header.cbModulus) +
                              3 * static_cast<size_t>(header.cbPrime1) +
                              2 * static_cast<size_t>(header.cbPrime2);
      if (size >= expected) {
        const uint8_t* at = blob.data() + sizeof(header);
        auto take = [&at](ULONG count) {
          std::vector<uint8_t> v(at, at + count);
          at += count;
          return v;
        };
        out.e = take(header.cbPublicExp);
        out.n = take(header.cbModulus);
        out.p = take(header.cbPrime1);
        out.q = take(header.cbPrime2);
        at += 2 * static_cast<size_t>(header.cbPrime1) + header.cbPrime2;
        out.d = take(header.cbModulus);
        out.ok = true;
      }
    }
  }
  if (!blob.empty()) {
    ::SecureZeroMemory(blob.data(), blob.size());
  }
  if (key != nullptr) {
    ::BCryptDestroyKey(key);
  }
  if (algorithm != nullptr) {
    ::BCryptCloseAlgorithmProvider(algorithm, 0);
  }
  return out;
}

}  // namespace desktop
