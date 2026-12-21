#ifndef RUNNER_DESKTOP_H_
#define RUNNER_DESKTOP_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

// Windows desktop behaviour the Flutter template leaves out: one running
// copy, a window that reopens where it was, secrets kept out of clipboard
// history, and Windows' own RSA key generator.
namespace desktop {

// Name of the mutex held while the app runs. The installer waits on it too
// (app/installer/sshsync.iss).
extern const wchar_t kRunningMutex[];

// Returns true if this is the only copy for this user session. Otherwise the
// running copy's window is brought to the front and this one should exit.
bool ClaimSingleInstance(const wchar_t* window_class);

// Moves the (still hidden) window to where it was last closed, or to the
// middle of the screen the first time or if that screen is gone.
void RestorePlacement(HWND window);

// Shows the window, maximized if it was closed that way.
void ShowRestored(HWND window);

// Remembers position, size and whether it is maximized (HKCU).
void SavePlacement(HWND window);

// Puts |text| (UTF-8) on the clipboard, marked so that clipboard history
// (Win+V), cloud clipboard and clipboard managers leave it alone.
bool CopySensitive(HWND owner, const std::string& text);

// Empties the clipboard.
bool ClearClipboard(HWND owner);

struct RsaKey {
  bool ok = false;
  // Big-endian numbers.
  std::vector<uint8_t> n, e, d, p, q;
};

// Makes an RSA key with Windows' CNG. Takes seconds: call it off the UI
// thread.
RsaKey GenerateRsa(ULONG bits);

}  // namespace desktop

#endif  // RUNNER_DESKTOP_H_
