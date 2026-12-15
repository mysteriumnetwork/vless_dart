#ifndef FLUTTER_PLUGIN_VLESS_DART_CORE_SERVICE_H_
#define FLUTTER_PLUGIN_VLESS_DART_CORE_SERVICE_H_

#include <windows.h>

#include <atomic>
#include <functional>
#include <mutex>
#include <string>
#include <thread>

namespace vless_dart {

// The path of |name| in the directory that holds |module_path|, or empty when
// |module_path| names no directory.
//
// Never a bare file name. The service runs whatever path it is registered
// with as LocalSystem, so it has to be the app's own copy and nothing a search
// could substitute.
std::wstring SiblingPath(const std::wstring& module_path,
                         const std::wstring& name);

// The running executable's own path, or empty if it cannot be read in full.
std::wstring ModulePath();

// A connection to the core over its named pipe: the greeting, a reader thread
// for every line after it, and writes.
class CoreConnection {
 public:
  // Called on the reader thread for every line the core writes after its
  // greeting, and with an empty string once the core closes the pipe. Not
  // called for a Close() of our own.
  using LineHandler = std::function<void(const std::string&)>;

  enum class Outcome {
    kAttached,
    // Nothing is listening on the pipe.
    kNoPipe,
    // The core closed the pipe before greeting, as one that is stopping does.
    kGone,
    kFailed,
  };

  CoreConnection();
  ~CoreConnection();

  CoreConnection(const CoreConnection&) = delete;
  CoreConnection& operator=(const CoreConnection&) = delete;

  // Opens |pipe_path|, checks that |server_pid| is the process serving it,
  // and reads the greeting into |greeting| before returning, giving up after
  // |timeout_ms|. Fills |error| for anything but kAttached.
  Outcome Open(const std::wstring& pipe_path, DWORD server_pid,
               DWORD timeout_ms, LineHandler on_line, std::string* greeting,
               std::string* error);

  // Closes the pipe. The core keeps whatever tunnel it has. Safe to call when
  // nothing is open.
  void Close();

  bool Attached() const { return attached_.load(); }

  // Writes one line. Returns false if the core is gone or has stopped
  // reading.
  bool Send(const std::string& line);

 private:
  void ReadLoop(std::string pending);
  void Deliver(std::string* pending);

  HANDLE pipe_ = nullptr;
  // Ends the reader's wait on a read, for Close().
  HANDLE stop_event_ = nullptr;
  HANDLE write_event_ = nullptr;

  std::thread reader_;
  std::atomic<bool> attached_{false};
  LineHandler on_line_;
  std::mutex write_mutex_;
};

// vless_core.exe as the Windows service that owns the tunnel.
//
// The tunnel belongs to the service rather than to this process, so it
// outlives the app: a crash, Task Manager or a logoff leaves it up, as
// WireGuard's tunnel service does. Quitting from the app disconnects first,
// from Dart. With no tunnel and nobody attached, the service stops itself.
class CoreService {
 public:
  using LineHandler = CoreConnection::LineHandler;

  CoreService() = default;
  ~CoreService() = default;

  CoreService(const CoreService&) = delete;
  CoreService& operator=(const CoreService&) = delete;

  // Registers the service to run |exe_path|, or points an existing one at it,
  // starts it unless it is running, and attaches. |greeting| is set only when
  // this call attached. Blocks for as long as the service takes to start.
  bool Ensure(const std::wstring& exe_path, LineHandler on_line,
              std::string* greeting, std::string* error);

  // Attaches if the service is already running, and does nothing otherwise.
  // Returns whether it is attached. |error| is left empty when there was
  // simply nothing to attach to.
  bool AttachIfRunning(LineHandler on_line, std::string* greeting,
                       std::string* error);

  // Closes the pipe and leaves the service, and its tunnel, as they are.
  void Detach() { connection_.Close(); }

  bool Attached() const { return connection_.Attached(); }

  bool Send(const std::string& line) { return connection_.Send(line); }

  // Whether no core can be running: the service is stopped, or was never
  // registered. A DNS rule found then is a leftover. When this cannot tell,
  // it says no, since removing a live tunnel's rule leaks every lookup.
  static bool Stopped();

 private:
  CoreConnection connection_;
};

}  // namespace vless_dart

#endif  // FLUTTER_PLUGIN_VLESS_DART_CORE_SERVICE_H_
