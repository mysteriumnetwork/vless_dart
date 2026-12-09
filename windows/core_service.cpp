#include "core_service.h"

namespace vless_dart {

namespace {

// Both are a contract with vless-core's cmd/vless_core/service.go, which runs
// under this name and listens on this pipe.
constexpr wchar_t kServiceName[] = L"MysteriumVPNVless";
constexpr wchar_t kPipePath[] = L"\\\\.\\pipe\\MysteriumVPNVless";

constexpr wchar_t kServiceDisplayName[] = L"Mysterium VPN VLESS tunnel";
constexpr wchar_t kServiceDescription[] =
    L"Carries the Mysterium VPN VLESS tunnel, so it stays up while the app "
    L"is closed. Started by the app; stops itself when idle.";

// As WireGuard's tunnel service: started only once networking is.
// Double-null-terminated; the literal supplies the second.
constexpr wchar_t kDependencies[] = L"Nsi\0TcpIp\0";

// How long a start or a stop of the service is waited for. Starting includes
// launching a ~45 MB executable, which a cold disk or a virus scan can stretch.
constexpr DWORD kStateTimeoutMs = 10000;
constexpr DWORD kPollMs = 50;

// For the pipe to be free and the greeting to arrive. The core writes it the
// moment a client is accepted.
constexpr DWORD kGreetingTimeoutMs = 3000;

// The core reads continuously, so a write that waits this long means it has
// stopped. Sends run on the platform thread, which must not hang on it.
constexpr DWORD kWriteTimeoutMs = 2000;

// A service found idle and on its way out is started again; past this many
// rounds of that, something else is wrong.
constexpr int kAttachAttempts = 3;

// After a crash. The restarted core clears the DNS rule its predecessor left.
constexpr DWORD kRestartDelayMs = 1000;
// Seconds without a crash after which the count of them starts over.
constexpr DWORD kFailureResetSeconds = 24 * 60 * 60;

// Far past any line of the protocol: a status, a pair of counters, an error
// message. Output with no newline in it is not the protocol, and without a
// bound it would be held in memory for as long as it kept coming.
constexpr size_t kMaxLineBytes = 64 * 1024;

// The longest path Windows accepts, in characters.
constexpr size_t kMaxPathChars = 32768;

std::string ErrorMessage(const char* what, DWORD code) {
  return std::string(what) + " failed with " +
         std::to_string(static_cast<unsigned long>(code));
}

std::string LastErrorMessage(const char* what) {
  return ErrorMessage(what, GetLastError());
}

bool PipeClosed(DWORD code) {
  return code == ERROR_BROKEN_PIPE || code == ERROR_PIPE_NOT_CONNECTED;
}

// Owns a service or service-manager handle.
class ScHandle {
 public:
  explicit ScHandle(SC_HANDLE handle = nullptr) : handle_(handle) {}
  ~ScHandle() { reset(nullptr); }

  ScHandle(const ScHandle&) = delete;
  ScHandle& operator=(const ScHandle&) = delete;

  SC_HANDLE get() const { return handle_; }
  explicit operator bool() const { return handle_ != nullptr; }

  void reset(SC_HANDLE handle) {
    if (handle_ != nullptr) {
      CloseServiceHandle(handle_);
    }
    handle_ = handle;
  }

 private:
  SC_HANDLE handle_;
};

bool QueryStatus(SC_HANDLE service, SERVICE_STATUS_PROCESS* status) {
  DWORD needed = 0;
  return QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO,
                              reinterpret_cast<LPBYTE>(status),
                              sizeof(*status), &needed) != FALSE;
}

// Polls until the service leaves |state|. False on a failed query or when it
// is still there at the deadline.
bool WaitWhile(SC_HANDLE service, DWORD state, SERVICE_STATUS_PROCESS* status) {
  const ULONGLONG deadline = GetTickCount64() + kStateTimeoutMs;
  while (true) {
    if (!QueryStatus(service, status)) {
      return false;
    }
    if (status->dwCurrentState != state) {
      return true;
    }
    if (GetTickCount64() >= deadline) {
      return false;
    }
    Sleep(kPollMs);
  }
}

// Creates the service, or points an existing one at |exe_path|. The packaged
// app moves to a new directory with every update, and a service left on the
// old path would run a core that is no longer there.
bool Register(SC_HANDLE manager, const std::wstring& exe_path, ScHandle* out,
              std::string* error) {
  // Quoted, or a path with a space in it -- "Program Files" -- is the
  // unquoted-service-path hole: Windows tries each prefix in turn as an
  // executable, as LocalSystem.
  const std::wstring command = L"\"" + exe_path + L"\"";
  constexpr DWORD kAccess =
      SERVICE_QUERY_STATUS | SERVICE_START | SERVICE_CHANGE_CONFIG;

  SC_HANDLE service = OpenServiceW(manager, kServiceName, kAccess);
  if (service == nullptr) {
    if (GetLastError() != ERROR_SERVICE_DOES_NOT_EXIST) {
      *error = LastErrorMessage("OpenService");
      return false;
    }
    service = CreateServiceW(
        manager, kServiceName, kServiceDisplayName, kAccess,
        SERVICE_WIN32_OWN_PROCESS, SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL,
        command.c_str(), nullptr, nullptr, kDependencies,
        nullptr,  // LocalSystem
        nullptr);
    if (service == nullptr && GetLastError() == ERROR_SERVICE_EXISTS) {
      // Another instance of the app registered it in between.
      service = OpenServiceW(manager, kServiceName, kAccess);
    }
    if (service == nullptr) {
      *error = LastErrorMessage("CreateService");
      return false;
    }
  } else if (!ChangeServiceConfigW(
                 service, SERVICE_WIN32_OWN_PROCESS, SERVICE_DEMAND_START,
                 SERVICE_ERROR_NORMAL, command.c_str(), nullptr, nullptr,
                 kDependencies, nullptr, nullptr, kServiceDisplayName)) {
    *error = LastErrorMessage("ChangeServiceConfig");
    CloseServiceHandle(service);
    return false;
  }
  out->reset(service);

  // Best effort from here: a service without these still carries a tunnel.
  SERVICE_DESCRIPTIONW description = {};
  description.lpDescription = const_cast<LPWSTR>(kServiceDescription);
  ChangeServiceConfig2W(service, SERVICE_CONFIG_DESCRIPTION, &description);

  // A crashed core leaves its DNS rule behind, and nothing on the machine
  // resolves until it is gone. Restarted once, the core clears it on its way
  // up and, with no tunnel to carry, stops again when idle. Not every time:
  // a core that crashes as it starts would otherwise loop.
  SC_ACTION actions[] = {{SC_ACTION_RESTART, kRestartDelayMs},
                         {SC_ACTION_NONE, 0}};
  SERVICE_FAILURE_ACTIONSW failure = {};
  failure.dwResetPeriod = kFailureResetSeconds;
  failure.cActions = static_cast<DWORD>(sizeof(actions) / sizeof(actions[0]));
  failure.lpsaActions = actions;
  ChangeServiceConfig2W(service, SERVICE_CONFIG_FAILURE_ACTIONS, &failure);
  return true;
}

// Brings the service to running, starting it if it is stopped, and leaves its
// status in |status|.
bool BringUp(SC_HANDLE service, SERVICE_STATUS_PROCESS* status,
             std::string* error) {
  if (!QueryStatus(service, status)) {
    *error = LastErrorMessage("QueryServiceStatusEx");
    return false;
  }
  if (status->dwCurrentState == SERVICE_STOP_PENDING &&
      !WaitWhile(service, SERVICE_STOP_PENDING, status)) {
    *error = "the VLESS service did not finish stopping";
    return false;
  }
  if (status->dwCurrentState == SERVICE_STOPPED) {
    if (!StartServiceW(service, 0, nullptr) &&
        GetLastError() != ERROR_SERVICE_ALREADY_RUNNING) {
      *error = LastErrorMessage("StartService");
      return false;
    }
    if (!QueryStatus(service, status)) {
      *error = LastErrorMessage("QueryServiceStatusEx");
      return false;
    }
  }
  if (status->dwCurrentState == SERVICE_START_PENDING &&
      !WaitWhile(service, SERVICE_START_PENDING, status)) {
    *error = "the VLESS service did not finish starting";
    return false;
  }
  if (status->dwCurrentState != SERVICE_RUNNING) {
    *error = "the VLESS service stopped as it started, with code " +
             std::to_string(static_cast<unsigned long>(
                 status->dwWin32ExitCode == ERROR_SERVICE_SPECIFIC_ERROR
                     ? status->dwServiceSpecificExitCode
                     : status->dwWin32ExitCode));
    return false;
  }
  return true;
}

enum class ReadResult { kData, kClosed, kTimedOut, kStopped, kFailed };

// One overlapped read, waiting up to |timeout_ms| and, if given, on |stop|.
// A read it gives up on is cancelled and waited out, so |overlapped| and
// |buffer| are free again when it returns.
ReadResult ReadOnce(HANDLE pipe, OVERLAPPED* overlapped, char* buffer,
                    DWORD size, DWORD timeout_ms, HANDLE stop, DWORD* read) {
  *read = 0;
  ResetEvent(overlapped->hEvent);
  if (!ReadFile(pipe, buffer, size, nullptr, overlapped)) {
    const DWORD code = GetLastError();
    if (PipeClosed(code)) {
      return ReadResult::kClosed;
    }
    if (code != ERROR_IO_PENDING) {
      return ReadResult::kFailed;
    }
    HANDLE waits[] = {overlapped->hEvent, stop};
    const DWORD count = stop == nullptr ? 1 : 2;
    const DWORD waited =
        WaitForMultipleObjects(count, waits, FALSE, timeout_ms);
    if (waited != WAIT_OBJECT_0) {
      CancelIoEx(pipe, overlapped);
      DWORD ignored = 0;
      GetOverlappedResult(pipe, overlapped, &ignored, TRUE);
      if (waited == WAIT_TIMEOUT) {
        return ReadResult::kTimedOut;
      }
      return waited == WAIT_OBJECT_0 + 1 ? ReadResult::kStopped
                                         : ReadResult::kFailed;
    }
  }
  if (!GetOverlappedResult(pipe, overlapped, read, FALSE)) {
    return PipeClosed(GetLastError()) ? ReadResult::kClosed
                                      : ReadResult::kFailed;
  }
  return ReadResult::kData;
}

// Takes the first complete line off the front of |pending|, without its
// line ending. False when there is none yet.
bool TakeLine(std::string* pending, std::string* line) {
  const size_t newline = pending->find('\n');
  if (newline == std::string::npos) {
    return false;
  }
  *line = pending->substr(0, newline);
  if (!line->empty() && line->back() == '\r') {
    line->pop_back();
  }
  pending->erase(0, newline + 1);
  return true;
}

}  // namespace

std::wstring SiblingPath(const std::wstring& module_path,
                         const std::wstring& name) {
  const size_t slash = module_path.find_last_of(L"\\/");
  if (slash == std::wstring::npos) {
    return std::wstring();
  }
  return module_path.substr(0, slash + 1) + name;
}

std::wstring ModulePath() {
  // GetModuleFileNameW truncates a path that does not fit and still reports
  // success, and a truncated path is a different path. Grow until it fits.
  std::wstring path(MAX_PATH, L'\0');
  while (true) {
    const DWORD length = GetModuleFileNameW(
        nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (length == 0) {
      return std::wstring();
    }
    if (length < path.size()) {
      path.resize(length);
      return path;
    }
    if (path.size() >= kMaxPathChars) {
      return std::wstring();
    }
    path.resize(path.size() * 2);
  }
}

CoreConnection::CoreConnection() {
  stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  write_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
}

CoreConnection::~CoreConnection() {
  Close();
  if (stop_event_ != nullptr) {
    CloseHandle(stop_event_);
  }
  if (write_event_ != nullptr) {
    CloseHandle(write_event_);
  }
}

CoreConnection::Outcome CoreConnection::Open(const std::wstring& pipe_path,
                                             DWORD server_pid,
                                             DWORD timeout_ms,
                                             LineHandler on_line,
                                             std::string* greeting,
                                             std::string* error) {
  if (attached_.load()) {
    *error = "already attached to the core";
    return Outcome::kFailed;
  }
  if (stop_event_ == nullptr || write_event_ == nullptr) {
    *error = "could not create the events the pipe needs";
    return Outcome::kFailed;
  }
  // A previous connection the core closed leaves its reader joinable and its
  // handle open. Assigning over a joinable std::thread terminates the
  // process.
  Close();

  const ULONGLONG deadline = GetTickCount64() + timeout_ms;
  HANDLE pipe = INVALID_HANDLE_VALUE;
  while (true) {
    // Identification only: whoever serves the pipe learns who we are but
    // cannot act as us, which matters with an elevated token on this end.
    pipe = CreateFileW(pipe_path.c_str(), GENERIC_READ | GENERIC_WRITE, 0,
                       nullptr, OPEN_EXISTING,
                       FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT |
                           SECURITY_IDENTIFICATION,
                       nullptr);
    if (pipe != INVALID_HANDLE_VALUE) {
      break;
    }
    const DWORD code = GetLastError();
    if (code == ERROR_FILE_NOT_FOUND) {
      *error = "the core is not listening";
      return Outcome::kNoPipe;
    }
    if (code != ERROR_PIPE_BUSY) {
      *error = ErrorMessage("CreateFile(pipe)", code);
      return Outcome::kFailed;
    }
    // Every instance is taken for the moment. The core makes another as soon
    // as it accepts one.
    const ULONGLONG now = GetTickCount64();
    if (now >= deadline ||
        !WaitNamedPipeW(pipe_path.c_str(),
                        static_cast<DWORD>(deadline - now))) {
      if (GetLastError() == ERROR_FILE_NOT_FOUND) {
        *error = "the core is not listening";
        return Outcome::kNoPipe;
      }
      *error = "the core's pipe stayed busy";
      return Outcome::kFailed;
    }
  }

  // Whoever serves this name is sent the config, and the session's
  // credentials with it. The core creates the pipe first-instance-only, which
  // keeps a squatter out while it runs, but not while it is stopped.
  ULONG pid = 0;
  if (!GetNamedPipeServerProcessId(pipe, &pid)) {
    // Hung up on already, as a core that is stopping does.
    CloseHandle(pipe);
    *error = "the core closed the pipe before greeting";
    return Outcome::kGone;
  }
  if (pid != server_pid) {
    CloseHandle(pipe);
    *error = "the core's pipe is served by another process";
    return Outcome::kFailed;
  }

  // Read here rather than by the reader thread, so the caller knows the
  // tunnel's status before it answers anyone: the app asks for it straight
  // after initialize, to find a tunnel left up while it was away.
  OVERLAPPED overlapped = {};
  overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (overlapped.hEvent == nullptr) {
    CloseHandle(pipe);
    *error = LastErrorMessage("CreateEvent");
    return Outcome::kFailed;
  }
  std::string pending;
  std::string line;
  char buffer[4096];
  Outcome outcome = Outcome::kAttached;
  while (!TakeLine(&pending, &line)) {
    const ULONGLONG now = GetTickCount64();
    DWORD read = 0;
    const ReadResult result =
        now >= deadline
            ? ReadResult::kTimedOut
            : ReadOnce(pipe, &overlapped, buffer,
                       static_cast<DWORD>(sizeof(buffer)),
                       static_cast<DWORD>(deadline - now), nullptr, &read);
    if (result == ReadResult::kClosed) {
      *error = "the core closed the pipe before greeting";
      outcome = Outcome::kGone;
      break;
    }
    if (result == ReadResult::kTimedOut) {
      *error = "the core did not greet in time";
      outcome = Outcome::kFailed;
      break;
    }
    if (result != ReadResult::kData) {
      *error = LastErrorMessage("ReadFile(pipe)");
      outcome = Outcome::kFailed;
      break;
    }
    pending.append(buffer, read);
    if (pending.size() > kMaxLineBytes) {
      *error = "the core's greeting is not the protocol";
      outcome = Outcome::kFailed;
      break;
    }
  }
  CloseHandle(overlapped.hEvent);
  if (outcome != Outcome::kAttached) {
    CloseHandle(pipe);
    return outcome;
  }

  *greeting = line;
  {
    std::lock_guard<std::mutex> lock(write_mutex_);
    pipe_ = pipe;
  }
  on_line_ = std::move(on_line);
  ResetEvent(stop_event_);
  attached_.store(true);
  // Whatever arrived with the greeting goes first.
  reader_ = std::thread(&CoreConnection::ReadLoop, this, std::move(pending));
  return Outcome::kAttached;
}

void CoreConnection::Close() {
  if (stop_event_ != nullptr) {
    SetEvent(stop_event_);
  }
  // Joined unconditionally rather than behind attached_: the core can close
  // the pipe on its own, which clears the flag from the reader thread, and a
  // thread left joinable here would terminate the app at destruction.
  if (reader_.joinable()) {
    reader_.join();
  }
  attached_.store(false);

  std::lock_guard<std::mutex> lock(write_mutex_);
  if (pipe_ != nullptr) {
    CloseHandle(pipe_);
    pipe_ = nullptr;
  }
}

bool CoreConnection::Send(const std::string& line) {
  std::lock_guard<std::mutex> lock(write_mutex_);
  if (pipe_ == nullptr || !attached_.load()) {
    return false;
  }
  const std::string payload = line + "\n";
  size_t total = 0;
  while (total < payload.size()) {
    OVERLAPPED overlapped = {};
    overlapped.hEvent = write_event_;
    ResetEvent(write_event_);
    DWORD written = 0;
    if (!WriteFile(pipe_, payload.data() + total,
                   static_cast<DWORD>(payload.size() - total), nullptr,
                   &overlapped)) {
      if (GetLastError() != ERROR_IO_PENDING) {
        return false;
      }
      if (WaitForSingleObject(write_event_, kWriteTimeoutMs) !=
          WAIT_OBJECT_0) {
        // Better a command that fails than a platform thread that hangs.
        CancelIoEx(pipe_, &overlapped);
        GetOverlappedResult(pipe_, &overlapped, &written, TRUE);
        return false;
      }
    }
    if (!GetOverlappedResult(pipe_, &overlapped, &written, FALSE) ||
        written == 0) {
      return false;
    }
    total += written;
  }
  return true;
}

void CoreConnection::Deliver(std::string* pending) {
  std::string line;
  while (TakeLine(pending, &line)) {
    if (!line.empty() && on_line_) {
      on_line_(line);
    }
  }
  if (pending->size() > kMaxLineBytes) {
    // Dropped, and the rest of it will be when its newline arrives: no
    // protocol line is this long, so nothing that parses is lost.
    pending->clear();
  }
}

void CoreConnection::ReadLoop(std::string pending) {
  Deliver(&pending);

  bool stopped = false;
  OVERLAPPED overlapped = {};
  overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (overlapped.hEvent != nullptr) {
    char buffer[4096];
    while (true) {
      DWORD read = 0;
      const ReadResult result =
          ReadOnce(pipe_, &overlapped, buffer,
                   static_cast<DWORD>(sizeof(buffer)), INFINITE, stop_event_,
                   &read);
      if (result == ReadResult::kStopped) {
        stopped = true;
        break;
      }
      if (result != ReadResult::kData) {
        break;
      }
      pending.append(buffer, read);
      Deliver(&pending);
    }
    CloseHandle(overlapped.hEvent);
  }

  // Cleared here, not only in Close: the core closing the pipe is news, and
  // a flag left set would have every later command written to nobody.
  attached_.store(false);

  // An empty line means the core is gone, so whoever is waiting on it stops
  // waiting rather than hanging on a reply that will never come. Not for a
  // close of our own: nobody is waiting, and the core is fine.
  if (!stopped && on_line_) {
    on_line_(std::string());
  }
}

bool CoreService::Ensure(const std::wstring& exe_path, LineHandler on_line,
                         std::string* greeting, std::string* error) {
  if (connection_.Attached()) {
    return true;
  }
  if (exe_path.empty()) {
    *error = "the core's location could not be resolved";
    return false;
  }

  ScHandle manager(OpenSCManagerW(nullptr, nullptr,
                                  SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE));
  if (!manager) {
    *error = LastErrorMessage("OpenSCManager");
    return false;
  }
  ScHandle service;
  if (!Register(manager.get(), exe_path, &service, error)) {
    return false;
  }

  for (int attempt = 0; attempt < kAttachAttempts; ++attempt) {
    SERVICE_STATUS_PROCESS status = {};
    if (!BringUp(service.get(), &status, error)) {
      return false;
    }
    const CoreConnection::Outcome outcome =
        connection_.Open(kPipePath, status.dwProcessId, kGreetingTimeoutMs,
                         on_line, greeting, error);
    if (outcome == CoreConnection::Outcome::kAttached) {
      return true;
    }
    if (outcome == CoreConnection::Outcome::kFailed) {
      return false;
    }
    // Gone or going: it sat idle and is stopping. Start it again once it has.
  }
  return false;
}

bool CoreService::AttachIfRunning(LineHandler on_line, std::string* greeting,
                                  std::string* error) {
  if (connection_.Attached()) {
    return true;
  }
  ScHandle manager(OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT));
  if (!manager) {
    *error = LastErrorMessage("OpenSCManager");
    return false;
  }
  ScHandle service(OpenServiceW(manager.get(), kServiceName,
                                SERVICE_QUERY_STATUS));
  if (!service) {
    if (GetLastError() != ERROR_SERVICE_DOES_NOT_EXIST) {
      *error = LastErrorMessage("OpenService");
    }
    return false;
  }
  SERVICE_STATUS_PROCESS status = {};
  if (!QueryStatus(service.get(), &status)) {
    *error = LastErrorMessage("QueryServiceStatusEx");
    return false;
  }
  // Restarting after a crash, say. Worth the wait: it may be bringing up
  // nothing, but the app is about to ask what it is.
  if (status.dwCurrentState == SERVICE_START_PENDING) {
    WaitWhile(service.get(), SERVICE_START_PENDING, &status);
  }
  if (status.dwCurrentState != SERVICE_RUNNING) {
    return false;
  }
  const CoreConnection::Outcome outcome =
      connection_.Open(kPipePath, status.dwProcessId, kGreetingTimeoutMs,
                       std::move(on_line), greeting, error);
  if (outcome == CoreConnection::Outcome::kNoPipe ||
      outcome == CoreConnection::Outcome::kGone) {
    // Stopping, having sat idle: there is nothing to attach to.
    error->clear();
  }
  return outcome == CoreConnection::Outcome::kAttached;
}

bool CoreService::Stopped() {
  ScHandle manager(OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT));
  if (!manager) {
    return false;
  }
  ScHandle service(OpenServiceW(manager.get(), kServiceName,
                                SERVICE_QUERY_STATUS));
  if (!service) {
    return GetLastError() == ERROR_SERVICE_DOES_NOT_EXIST;
  }
  SERVICE_STATUS_PROCESS status = {};
  return QueryStatus(service.get(), &status) &&
         status.dwCurrentState == SERVICE_STOPPED;
}

}  // namespace vless_dart
