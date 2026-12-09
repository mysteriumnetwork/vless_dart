#include "core_service.h"

#include <gtest/gtest.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace vless_dart {
namespace {

constexpr std::chrono::seconds kPatience(15);
constexpr DWORD kPatienceMs = 15000;

// What the handler records for the empty line that reports the core gone.
constexpr char kGone[] = "<gone>";

constexpr char kGreeting[] = "event=ready status=connected version=test";

std::wstring UniquePipePath() {
  static std::atomic<int> counter{0};
  return L"\\\\.\\pipe\\vless_dart_test_" +
         std::to_wstring(GetCurrentProcessId()) + L"_" +
         std::to_wstring(counter++);
}

// What the reader thread has delivered, with a way to wait for more.
class Lines {
 public:
  void Add(const std::string& line) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      lines_.push_back(line);
    }
    changed_.notify_all();
  }

  bool WaitFor(const std::string& line) {
    std::unique_lock<std::mutex> lock(mutex_);
    return changed_.wait_for(lock, kPatience, [&] {
      return std::find(lines_.begin(), lines_.end(), line) != lines_.end();
    });
  }

  bool Has(const std::string& line) {
    std::lock_guard<std::mutex> lock(mutex_);
    return std::find(lines_.begin(), lines_.end(), line) != lines_.end();
  }

 private:
  std::mutex mutex_;
  std::condition_variable changed_;
  std::vector<std::string> lines_;
};

// Waits out one overlapped operation that the call returning |started| began.
// Read straight after that call, while its last error is still its own.
bool Finish(HANDLE handle, OVERLAPPED* overlapped, BOOL started,
            DWORD* transferred) {
  if (!started && GetLastError() != ERROR_IO_PENDING) {
    return false;
  }
  if (WaitForSingleObject(overlapped->hEvent, kPatienceMs) != WAIT_OBJECT_0) {
    CancelIoEx(handle, overlapped);
    GetOverlappedResult(handle, overlapped, transferred, TRUE);
    return false;
  }
  return GetOverlappedResult(handle, overlapped, transferred, FALSE) != FALSE;
}

// The core's end of the pipe, served from this process. Overlapped, as the
// core's is, so the test can write while a read is outstanding.
class PipeServer {
 public:
  explicit PipeServer(const std::wstring& path) {
    // Not first-instance-only, unlike the core's: a test that brings the
    // core back reuses the name while the client still holds the old end.
    handle_ = CreateNamedPipeW(
        path.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT |
            PIPE_REJECT_REMOTE_CLIENTS,
        PIPE_UNLIMITED_INSTANCES, 64 * 1024, 64 * 1024, 0, nullptr);
  }

  ~PipeServer() {
    Join();
    HangUp();
  }

  PipeServer(const PipeServer&) = delete;
  PipeServer& operator=(const PipeServer&) = delete;

  bool Valid() const { return handle_ != INVALID_HANDLE_VALUE; }

  // Waits for a client on a thread of its own and then runs |then| there:
  // the client does not return from Open until it has been greeted.
  void Accept(std::function<void(PipeServer*)> then) {
    accept_ = std::thread([this, then] {
      if (WaitForClient() && then) {
        then(this);
      }
    });
  }

  void Join() {
    if (accept_.joinable()) {
      accept_.join();
    }
  }

  bool Write(const std::string& text) {
    OVERLAPPED overlapped = {};
    overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    DWORD written = 0;
    const BOOL started =
        WriteFile(handle_, text.data(), static_cast<DWORD>(text.size()),
                  nullptr, &overlapped);
    const bool ok = Finish(handle_, &overlapped, started, &written) &&
                    written == text.size();
    CloseHandle(overlapped.hEvent);
    return ok;
  }

  // Reads until a whole line has arrived. False once the client is gone.
  bool ReadLine(std::string* line) {
    while (true) {
      const size_t newline = pending_.find('\n');
      if (newline != std::string::npos) {
        *line = pending_.substr(0, newline);
        pending_.erase(0, newline + 1);
        return true;
      }
      char buffer[4096];
      OVERLAPPED overlapped = {};
      overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
      DWORD read = 0;
      const BOOL started = ReadFile(handle_, buffer,
                                    static_cast<DWORD>(sizeof(buffer)),
                                    nullptr, &overlapped);
      const bool ok = Finish(handle_, &overlapped, started, &read);
      CloseHandle(overlapped.hEvent);
      if (!ok || read == 0) {
        return false;
      }
      pending_.append(buffer, read);
    }
  }

  // Hangs up on the client, as a core that stops or crashes does.
  void HangUp() {
    if (handle_ != INVALID_HANDLE_VALUE) {
      DisconnectNamedPipe(handle_);
      CloseHandle(handle_);
      handle_ = INVALID_HANDLE_VALUE;
    }
  }

 private:
  bool WaitForClient() {
    OVERLAPPED overlapped = {};
    overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    bool connected = false;
    if (ConnectNamedPipe(handle_, &overlapped)) {
      connected = true;
    } else {
      const DWORD code = GetLastError();
      if (code == ERROR_PIPE_CONNECTED) {
        // The client was quicker. Nothing is pending, so nothing to wait on.
        connected = true;
      } else if (code == ERROR_IO_PENDING) {
        DWORD ignored = 0;
        connected =
            WaitForSingleObject(overlapped.hEvent, kPatienceMs) ==
                WAIT_OBJECT_0 &&
            GetOverlappedResult(handle_, &overlapped, &ignored, FALSE);
        if (!connected) {
          CancelIoEx(handle_, &overlapped);
          GetOverlappedResult(handle_, &overlapped, &ignored, TRUE);
        }
      }
    }
    CloseHandle(overlapped.hEvent);
    return connected;
  }

  HANDLE handle_ = INVALID_HANDLE_VALUE;
  std::thread accept_;
  std::string pending_;
};

void Greet(PipeServer* server) {
  server->Write(std::string(kGreeting) + "\n");
}

class CoreConnectionTest : public ::testing::Test {
 protected:
  CoreConnection::Outcome Open(const std::wstring& path,
                               DWORD server_pid = GetCurrentProcessId(),
                               DWORD timeout_ms = kPatienceMs) {
    return connection_.Open(
        path, server_pid, timeout_ms,
        [this](const std::string& line) {
          lines_.Add(line.empty() ? kGone : line);
        },
        &greeting_, &error_);
  }

  // Before the connection, so it outlives the reader thread that feeds it.
  Lines lines_;
  std::string greeting_;
  std::string error_;
  CoreConnection connection_;
};

TEST(SiblingPath, NamesAFileInTheSameDirectory) {
  EXPECT_EQ(SiblingPath(L"C:\\Program Files\\App\\app.exe", L"vless_core.exe"),
            L"C:\\Program Files\\App\\vless_core.exe");
  EXPECT_EQ(SiblingPath(L"C:/App/app.exe", L"vless_core.exe"),
            L"C:/App/vless_core.exe");
}

// The service runs what it is registered with as LocalSystem, and a bare name
// is no particular file.
TEST(SiblingPath, IsEmptyRatherThanABareName) {
  EXPECT_TRUE(SiblingPath(L"app.exe", L"vless_core.exe").empty());
  EXPECT_TRUE(SiblingPath(L"", L"vless_core.exe").empty());
}

TEST(ModulePath, IsThisExecutable) {
  const std::wstring path = ModulePath();
  ASSERT_FALSE(path.empty());
  EXPECT_NE(GetFileAttributesW(path.c_str()), INVALID_FILE_ATTRIBUTES);
  EXPECT_NE(path.find(L"vless_dart_test"), std::wstring::npos);
}

// The app asks for the status straight after initialize, so the greeting has
// to be in hand by the time Open returns rather than on its way.
TEST_F(CoreConnectionTest, ReadsTheGreetingBeforeReturning) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept(Greet);

  ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
  EXPECT_EQ(greeting_, kGreeting);
  EXPECT_TRUE(connection_.Attached());
}

TEST_F(CoreConnectionTest, CarriesLinesBothWays) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept(Greet);
  ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
  server.Join();

  // A read is outstanding on the reader thread the whole time, which a pipe
  // opened without overlapped I/O would make every write wait behind.
  ASSERT_TRUE(connection_.Send("cmd=stop"));
  std::string line;
  ASSERT_TRUE(server.ReadLine(&line));
  EXPECT_EQ(line, "cmd=stop");

  ASSERT_TRUE(server.Write("event=status status=disconnecting\n"));
  EXPECT_TRUE(lines_.WaitFor("event=status status=disconnecting"));
}

TEST_F(CoreConnectionTest, PassesOnWhatArrivedWithTheGreeting) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept([](PipeServer* s) {
    s->Write(std::string(kGreeting) + "\nevent=status status=connected\r\n");
  });

  ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
  EXPECT_EQ(greeting_, kGreeting);
  EXPECT_TRUE(lines_.WaitFor("event=status status=connected"));
}

TEST_F(CoreConnectionTest, ReportsTheCoreGoingAway) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept(Greet);
  ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
  server.Join();

  server.HangUp();
  EXPECT_TRUE(lines_.WaitFor(kGone));
  EXPECT_FALSE(connection_.Attached());
  EXPECT_FALSE(connection_.Send("cmd=stop"));
}

// Detaching leaves the tunnel to the service, and is no news to anyone.
TEST_F(CoreConnectionTest, SaysNothingOfAClosingOfItsOwn) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept(Greet);
  ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
  server.Join();

  connection_.Close();
  EXPECT_FALSE(connection_.Attached());

  std::string line;
  EXPECT_FALSE(server.ReadLine(&line));
  EXPECT_FALSE(lines_.Has(kGone));
}

TEST_F(CoreConnectionTest, AttachesAgainOnceTheCoreIsBack) {
  const std::wstring path = UniquePipePath();
  {
    PipeServer first(path);
    ASSERT_TRUE(first.Valid());
    first.Accept(Greet);
    ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
    first.Join();
    first.HangUp();
    ASSERT_TRUE(lines_.WaitFor(kGone));
  }

  // The first connection's reader has finished but is still joinable, and
  // its end of the pipe still open: Open has to put both away first.
  PipeServer second(path);
  ASSERT_TRUE(second.Valid());
  second.Accept([](PipeServer* s) {
    s->Write("event=ready status=disconnected version=test\n");
  });
  ASSERT_EQ(Open(path), CoreConnection::Outcome::kAttached) << error_;
  EXPECT_EQ(greeting_, "event=ready status=disconnected version=test");
  EXPECT_TRUE(connection_.Attached());
}

// The config, and the session's credentials with it, go to whoever serves the
// pipe, so a server that is not the service is refused before a word is read.
TEST_F(CoreConnectionTest, RefusesAPipeServedByAnotherProcess) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept(Greet);

  // Any id but ours stands in for a squatter's.
  EXPECT_EQ(Open(path, GetCurrentProcessId() + 4),
            CoreConnection::Outcome::kFailed);
  EXPECT_NE(error_.find("another process"), std::string::npos) << error_;
  EXPECT_FALSE(connection_.Attached());
}

TEST_F(CoreConnectionTest, ReportsAPipeNobodyServes) {
  EXPECT_EQ(Open(UniquePipePath()), CoreConnection::Outcome::kNoPipe);
  EXPECT_FALSE(connection_.Attached());
}

TEST_F(CoreConnectionTest, GivesUpOnACoreThatNeverGreets) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept(nullptr);

  EXPECT_EQ(Open(path, GetCurrentProcessId(), 200),
            CoreConnection::Outcome::kFailed);
  EXPECT_NE(error_.find("greet"), std::string::npos) << error_;
  EXPECT_FALSE(connection_.Attached());
}

// A service stopping as it sat idle hangs up on whoever arrives, which the
// caller takes as a cue to start it again rather than as a failure.
TEST_F(CoreConnectionTest, ReportsACoreThatHangsUpBeforeGreeting) {
  const std::wstring path = UniquePipePath();
  PipeServer server(path);
  ASSERT_TRUE(server.Valid());
  server.Accept([](PipeServer* s) { s->HangUp(); });

  EXPECT_EQ(Open(path), CoreConnection::Outcome::kGone) << error_;
  EXPECT_FALSE(connection_.Attached());
}

TEST_F(CoreConnectionTest, RefusesToSendWhileDetached) {
  EXPECT_FALSE(connection_.Send("cmd=stop"));
  connection_.Close();
  EXPECT_FALSE(connection_.Attached());
}

}  // namespace
}  // namespace vless_dart
