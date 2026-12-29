# vless_dart

VLESS client for Flutter on **iOS, macOS, Android and Windows**. The control
plane; the tunnel engine lives in
[vless-core](https://github.com/mysteriumnetwork/vless-core).

On Windows the core runs as a child process, `vless_core.exe`, which needs
administrator rights to create the wintun adapter and write routes. The app's
own runner requests elevation; the example here does not, so run it from an
elevated terminal or connect fails with "the core must run elevated to create
a tunnel adapter".

## Platform support

| | iOS | macOS | Android | Windows |
| --- | --- | --- | --- | --- |
| **Minimum version** | 15.0 | 13.0 | API 26 | 10, amd64 |
| **Engine runs in** | packet tunnel extension | packet tunnel extension | its own process, `:vless` | a child process |
| Connect / disconnect | ✅ | ✅ | ✅ | ✅ |
| Status stream | ✅ | ✅ | ✅ | ✅ |
| Tunnel statistics | ✅ | ✅ | ✅ | ✅ |
| Readiness probe before `connected` | ✅ | ✅ | ✅ | ✅ |
| `setupTunnel` prompts | VPN profile | VPN profile | VPN consent | nothing to prompt |
| `checkTunnelConfiguration` | profile exists | profile exists | consent granted | core running |
| Leaves chosen apps out of the tunnel | no | no | ✅ | ✅ from Windows 11 24H2 |
| Tunnels chosen apps only | no | no | no | ✅ from Windows 11 24H2 |
| Needs elevation | no | no | no | ✅ administrator |

Linux is not supported.

## What it supports

VLESS over **WebSocket + TLS** — the transport the Mysterium backend serves.
Anything else (REALITY, XHTTP, gRPC, mKCP, QUIC) raises
`UnsupportedVlessConfigException` rather than connecting over the wrong
transport. Unknown query parameters in a `vless://` URI are ignored.

Names resolve **IPv4-only** inside the tunnel, and IPv6 is captured but
refused, on every platform. Both halves matter and neither replaces the other —
see [How it works](#how-it-works).

`connect` resolves as soon as the tunnel has been *requested* to start, not
once it is up. Progress and failures arrive on `statusStream()`.

## Usage

```dart
final vpn = VlessDart();

await vpn.initialize(
  providerBundleIdentifier: 'com.example.app.XrayTunnel',
  localizedDescription: 'Example VPN',
);

if (!await vpn.checkTunnelConfiguration()) {
  await vpn.setupTunnel();            // prompts for VPN permission once
}

await vpn.connect(vlessUri);          // the raw vless:// URI from the API

vpn.statusStream().listen((status) => print(status.name));
final stats = await vpn.tunnelStatistics();
await vpn.disconnect();
```

`connect` takes the **raw URI**; parsing happens in Dart so a malformed or
unsupported config fails before anything reaches the platform.

> Credentials rotate per connection. Always connect with the URI from the latest
> API response — never cache or replay one.

`excludedApps` keeps the traffic of the named apps outside the tunnel, and on
Windows `includedApps` tunnels theirs only:

```dart
await vpn.connect(vlessUri, excludedApps: ['com.example.bank']);                // Android
await vpn.connect(vlessUri, excludedApps: [r'C:\Program Files\Bank\bank.exe']);  // Windows
await vpn.connect(vlessUri, includedApps: [r'C:\Program Files\Browser\*']);
```

See [Android](#android) and [Windows](#windows) for what that covers. iOS and
macOS ignore `excludedApps`; everything but Windows throws at `includedApps`.

## How it works

Every platform ends the same way: packets reach an authenticated **loopback
SOCKS5** inbound that Xray serves, and Xray carries them to the server over
VLESS/WS/TLS. The port is free-picked and the credentials are minted fresh per
session, so nothing else on the machine can use the proxy. What differs is only
how packets get as far as that inbound.

Two things are also common, and neither substitutes for the other:

* **Names resolve IPv4-only** inside the tunnel — a DNS outbound plus a
  port-53 routing rule scoped to the SOCKS inbound, under
  `queryStrategy: UseIPv4`. Unscoped, that rule would also catch Xray's own
  lookups and send them from the device in the clear.
* **IPv6 is captured, then dropped before the TCP/IP stack sees it.** Leaving
  it uncaptured routes IPv6 *around* the tunnel and leaks the real address on
  any dual-stack network. Refusing it *inside* the stack is worse: the stack
  completes the handshake before the proxy learns the destination is
  unreachable, so the client sees "connected, then closed" and Happy Eyeballs
  never falls back. Dropping the frame earlier produces silence, which it does
  recover from. The DNS half keeps normal browsing off IPv6 entirely; the
  packet half catches cached AAAA answers, DoH and literal IPv6 addresses.

`connected` is never reported on an established tunnel alone — a readiness
probe resolves a name through the proxy first, with an eight-second budget.
Xray dials its server only when there is something to carry, so a server that
is down, or that refuses the credentials, otherwise starts exactly like a
healthy one.

### Apple

```
app traffic
  → NEPacketTunnelFlow (utun)
  → packet bridge        (discards IPv6)
  → hev tun2socks
  → loopback SOCKS5 → Xray ──VLESS/WS/TLS──▶ server
```

The plugin owns the control plane (`NETunnelProviderManager`); the **host app**
owns the data plane. Each Apple platform needs its own packet tunnel extension
target whose principal class subclasses `VlessPacketTunnelProvider`:

```swift
import vless_tunnel_support

class PacketTunnelProvider: VlessPacketTunnelProvider {}
```

Add the **`vless-tunnel-support`** product from
[vless-core](https://github.com/mysteriumnetwork/vless-core) to that extension
target (not to the app target — the app gets `vless_dart` through Flutter).

iOS ends a packet tunnel at 50 MB, so the bridge caps its open sessions and
transfer buffers there; macOS has no such ceiling. The limits and how they were
measured live in vless-core.

### Android

```
app traffic
  → VpnService tun fd
  → tun2socks (gVisor, in-process)
  → loopback SOCKS5 → Xray ──VLESS/WS/TLS──▶ server
```

No extension target: the Go core is an AAR in the service's own process,
`:vless`, behind a foreground `VpnService`. Xray's own sockets are handed to
`VpnService.protect` through its dialer controller, which is what keeps the
transport out of the tunnel it is carrying — one unprotected socket would loop.

There is no persistent profile. Consent is granted to the app and revoked from
system settings, so `removeTunnelConfiguration` only disconnects.

`excludedApps` go to `VpnService.Builder.addDisallowedApplication`:

* Android fixes the list when the tunnel comes up, so a changed one takes a
  reconnect.
* It works by user ID, not by package: an app that shares its user ID with a
  listed one leaves the tunnel with it.
* A package that is not installed is skipped; it does not fail the connect.

The service declines Always-on VPN: a start from the system carries no config,
so there is nothing to bring up. Android applies that to the whole app,
including any VPN services the host declares itself, and greys out the setting
with "Not supported by this app". A host whose own services do support
Always-on can override it:

```xml
<service android:name="network.mysterium.vless_dart.VlessVpnService">
    <meta-data
        android:name="android.net.VpnService.SUPPORTS_ALWAYS_ON"
        android:value="true"
        tools:replace="android:value" />
</service>
```

A start without a config then stops the service if no session is up, and is
ignored while one is live.

### Windows

```
app traffic
  → wintun adapter
  → tun2socks (gVisor)        ─┐
  → loopback SOCKS5 → Xray     ├─ all inside vless_core.exe
                               ─┘
  ──VLESS/WS/TLS──▶ server
```

The core is a **child process**, driven over a line protocol on stdin/stdout,
because a Go panic — or tun2socks reaching zap's `Fatal` — calls `os.Exit`,
which in-process would take the app down with it. It is held in a job object
with `KILL_ON_JOB_CLOSE`, so an app crash cannot leave a configured adapter
behind.

Windows configures nothing for you. The core assigns the adapter's address,
adds `0.0.0.0/1` and `128.0.0.0/1` (which beat the existing default route on
longest-prefix match without replacing it), and adds a host route for the
server over the *physical* interface — the equivalent of `protect` on Android,
and the thing that stops the transport looping into its own tunnel.

DNS needs an NRPT rule as well as an adapter setting: Windows queries every
adapter's resolvers at once, and the LAN router is reached over an on-link
`/24` that beats the tunnel's `/1` halves. The rule is removed on disconnect,
on core death and at session end, and a leftover is cleared at startup.

`vless_core.exe` needs **administrator rights** to create the adapter and write
routes. The app's runner requests elevation and the core inherits it.

`excludedApps` and `includedApps` are the full paths of programs. A `*` at the
end takes every program whose path begins like that, as in
`C:\Program Files\App\*`, which is what an app with helper programs needs.

* It takes Windows 11 24H2 or Windows Server 2025. On an older Windows a connect
  with either list fails, and the reason is on the status stream.
* The lists are fixed when the tunnel comes up; a changed one takes a reconnect.
* A program that is not there is no reason to fail: it counts once it is.
* `includedApps` must not cover `vless_core.exe`, which is in the folder of your
  app: its connection to the server would go into its own tunnel. To include your
  app itself, name its one file.
* Names are looked up through the tunnel for all programs, as one service of
  Windows does that for everybody.

[splittunnel](https://github.com/mysteriumnetwork/wireguard_svc#split-tunneling)
is what does this in the core, and says more about it.

## The tunnel engine

The Xray core, the tun2socks bridge and `VlessPacketTunnelProvider` live in
[vless-core](https://github.com/mysteriumnetwork/vless-core), along with the
Swift suite and the instructions for building and publishing a core.

This package is deliberately free of them. It is pulled into the app process by
Flutter, and linking the core there would put a second Go runtime alongside
WireGuard's — which fails to link — besides colliding with vless-core's targets
in the same package graph.

## Troubleshooting

**`UnsupportedVlessConfigException: transport "tcp" is not supported`**
The URI was truncated before it reached the app. `cmd.exe` splits on the `&`
in a `vless://` URI, so `--dart-define=VLESS_URI=vless://...&host=...` delivers
only the first query parameter and `type=ws` is lost. Quote the whole argument,
or paste the URI into the example's text field and avoid the shell entirely.

**The status goes `connecting` → `disconnected` with a reason about elevation**
`vless_core.exe` could not create the wintun adapter. The app's runner requests
administrator rights, but the example app does not — run it from an elevated
terminal.

**The probe times out after eight seconds**
`resolving ... through the tunnel timed out`. Usually a spent credential:
Mysterium rotates them per connect, so a `vless://` URI that has already been
used produces a server which completes the TLS handshake, upgrades the
WebSocket, and then answers nothing. Uplink climbs, downlink stays at zero, and
at `warning` level Xray says nothing at all. Get a fresh URI before suspecting
the client.

**Connected, but pages load without their stylesheets**
The classic shape of IPv6 reaching a tunnel that refuses it inside the stack,
rather than dropping it before: the connection is accepted and then closed, so
Happy Eyeballs never falls back. Both halves of the IPv6 handling above have to
be in place. It looks intermittent because a warm socket pool hides it — a
private window reproduces it every time.

Also worth ruling out: the TLS ALPN. Xray's default offers `h2` first, and a
server that accepts it makes the WebSocket upgrade impossible — the handshake
succeeds, so the client believes it is connected while nothing crosses. The
config pins `http/1.1`; if you are debugging a fork, check that first.

**Windows has no DNS after a crash**
The NRPT rule points every lookup on the machine at a resolver inside the
tunnel. It is cleared on disconnect, on core death, at session end and at
startup — but a build predating that handling leaves one behind.
`Get-DnsClientNrptRule` shows it.

**Nothing at all on the status stream**
On Windows, core events reach the plugin's queue and are drained on the
platform thread via a message-only window. If events stop arriving while the
core is plainly running, that path is the first suspect — `OutputDebugStringA`
traces every line the core sends, visible in DebugView.

## Development

```sh
make check           # format + analyze + the Dart, Swift and Kotlin suites
make test-android    # build the example apk, then the Kotlin unit tests
make run-macos       # build, sync to the registered bundle, launch
make run-macos-auto  # same, connects on launch
make tunnel-logs     # stream the extension's os_log
make exit-ip         # confirm traffic leaves through the tunnel
```

`run-macos` syncs the build over the bundle LaunchServices has registered.
Without that step macOS keeps loading a stale copy of the extension, which looks
exactly like your changes having no effect.

`test-swift` covers the plugin's control plane, hosted by the macOS example
because the package depends on FlutterFramework and cannot run under
`swift test`. It raises the macOS floor of the Flutter-generated plugin package
first: Flutter hardcodes 10.15 there, below this package's floor, and Xcode's
test action refuses to link against the mismatch even though building tolerates
it. CI runs it with `SWIFT_TEST_SIGNING=off`: the tests reach nothing an
entitlement guards, and with signing off the host carries none to be refused
for.

The Windows tests live in `windows/test` and run on a Windows machine as part of
building the example: `flutter build windows --debug` in `example`, then
`vless_dart_test.exe` from the build tree. They start, stop and kill a stand-in
for the core, built beside the runner, so they need neither elevation nor a
network.

CI builds every platform's native code and runs each of these suites. None of
it brings a tunnel up: that takes a device, a VPN entitlement or an elevated
Windows session, and is still checked by hand.

## Licensing

MIT; see [LICENSE](LICENSE). The third-party components the tunnel engine
builds on are attributed in
[vless-core](https://github.com/mysteriumnetwork/vless-core)'s NOTICE.
