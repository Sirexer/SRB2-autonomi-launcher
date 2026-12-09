#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <wchar.h>
#include <windows.h>

#include <cctype>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr ULONG_PTR kLinkCopyDataTag = 0x53524232;  // 'SRB2'

bool StartsWithLinkScheme(const std::string& arg) {
  constexpr const char kPrefix[] = "srb2al://";
  constexpr size_t kLen = sizeof(kPrefix) - 1;
  if (arg.size() < kLen) return false;
  for (size_t i = 0; i < kLen; i++) {
    if (std::tolower(static_cast<unsigned char>(arg[i])) != kPrefix[i]) {
      return false;
    }
  }
  return true;
}

bool LooksLikeJoinLink(const std::string& arg) {
  if (!StartsWithLinkScheme(arg)) return false;
  std::string rest = arg.substr(9);
  const size_t q = rest.find_first_of("?#");
  if (q != std::string::npos) rest.resize(q);
  size_t parts = 0;
  size_t i = 0;
  while (i < rest.size()) {
    while (i < rest.size() && rest[i] == '/') i++;
    if (i >= rest.size()) break;
    parts++;
    while (i < rest.size() && rest[i] != '/') i++;
  }
  return parts >= 2 && parts <= 3;
}

std::string FindLinkArg() {
  for (const auto& arg : GetCommandLineArguments()) {
    if (StartsWithLinkScheme(arg) && arg.size() <= 4096) {
      return arg;
    }
  }
  return {};
}

}  // namespace

// One launcher at a time (per Windows session): two would fight over the
// antd port and the same settings and caches. A second start shows the
// window of the running launcher and exits. "--new-instance" skips this;
// "--wait-single-instance" waits briefly for the old process to exit and still
// acquires the mutex (used after self-update restarts).
static bool ShowRunningInstance(const wchar_t* command_line) {
  if (command_line != nullptr && ::wcsstr(command_line, L"--new-instance") != nullptr) {
    return false;
  }
  const bool wait_exit =
      command_line != nullptr && ::wcsstr(command_line, L"--wait-single-instance") != nullptr;
  // Kept open for the lifetime of the process: the name is taken until exit.
  HANDLE mutex = ::CreateMutexW(nullptr, FALSE, L"Local\\SRB2AutonomiLauncher.SingleInstance");
  if (::GetLastError() == ERROR_ALREADY_EXISTS && wait_exit) {
    for (int i = 0; i < 50 && ::GetLastError() == ERROR_ALREADY_EXISTS; i++) {
      if (mutex != nullptr) ::CloseHandle(mutex);
      ::Sleep(100);
      mutex = ::CreateMutexW(nullptr, FALSE, L"Local\\SRB2AutonomiLauncher.SingleInstance");
    }
  }
  if (::GetLastError() != ERROR_ALREADY_EXISTS) {
    return false;
  }
  if (mutex != nullptr) ::CloseHandle(mutex);
  HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"SRB2 Autonomi Launcher");
  if (existing != nullptr) {
    const std::string link = FindLinkArg();
    if (!link.empty()) {
      COPYDATASTRUCT cds{};
      cds.dwData = kLinkCopyDataTag;
      cds.cbData = static_cast<DWORD>(link.size());
      cds.lpData = const_cast<char*>(link.data());
      ::SendMessageW(existing, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds));
    }
    ::ShowWindow(existing, ::IsIconic(existing) ? SW_RESTORE : SW_SHOW);
    ::SetForegroundWindow(existing);
  }
  return true;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  if (ShowRunningInstance(command_line)) {
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  // Dart (and with it the audio engine, miniaudio) runs on its own thread,
  // not on this window thread. Since Flutter merged the two threads by
  // default, miniaudio's CoInitializeEx(MULTITHREADED) failed here (this
  // thread is STA, see above) while its unconditional CoUninitialize still
  // ran, taking COM away from the window thread: the next file dialog
  // (IFileDialog) then hung the whole launcher.
  project.set_ui_thread_policy(flutter::UIThreadPolicy::RunOnSeparateThread);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  // Rendering: Flutter's default (Impeller on Windows). The NVIDIA driver
  // crashes (nvwgf2umx.dll, 0xc0000005) came with Flutter 3.50.0, with Skia
  // too; builds are pinned to 3.47.9 again (.github/workflows/build.yml),
  // which ran fine with Impeller. "--skia" on the launcher's command line
  // switches to Skia, "--impeller" forces Impeller.
  bool skia = false, impeller = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--skia") skia = true;
    if (arg == "--impeller") impeller = true;
  }
  if (skia) {
    project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  } else if (impeller) {
    project.set_impeller_switch(flutter::ImpellerSwitch::Enabled);
  }

  const bool compact_mode = LooksLikeJoinLink(FindLinkArg());
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, compact_mode);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (compact_mode) {
    constexpr unsigned int kCompactW = 560;
    constexpr unsigned int kCompactH = 540;
    size = Win32Window::Size(kCompactW, kCompactH);
    RECT work{};
    if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0)) {
      HMONITOR mon = ::MonitorFromPoint(POINT{work.left, work.top},
                                        MONITOR_DEFAULTTOPRIMARY);
      UINT dpi = ::FlutterDesktopGetDpiForMonitor(mon);
      if (dpi == 0) dpi = 96;
      const int work_w_log = MulDiv(work.right - work.left, 96, dpi);
      const int work_h_log = MulDiv(work.bottom - work.top, 96, dpi);
      const int left_log = MulDiv(work.left, 96, dpi);
      const int top_log = MulDiv(work.top, 96, dpi);
      origin = Win32Window::Point(
          left_log + (work_w_log > static_cast<int>(kCompactW)
                          ? (work_w_log - static_cast<int>(kCompactW)) / 2
                          : 0),
          top_log + (work_h_log > static_cast<int>(kCompactH)
                         ? (work_h_log - static_cast<int>(kCompactH)) / 2
                         : 0));
    }
  }
  if (!window.Create(L"SRB2 Autonomi Launcher", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
