## Unreleased

* Android: `connect` takes `excludedApps`, the packages whose traffic stays
  outside the tunnel. One that is not installed is skipped rather than failing
  the connect. The list is fixed when the tunnel comes up, so a changed one
  takes a reconnect. iOS and macOS ignore it.
* Windows: `connect` takes `excludedApps` as well, and `includedApps`, the only
  ones that use the tunnel. An app is the path of a program, or of a folder with
  `\*` behind it. It takes Windows 11 24H2 or Windows Server 2025; on an older
  one such a connect fails and says why. So it does with a core from before
  there were lists, which would have left them out. The other platforms throw at
  `includedApps`.
* Windows: names are found again right after a core that crashed. Now and then
  Windows missed that the plugin had cleared the core's DNS policy, and lookups
  kept failing. It is now told.

## 0.4.7

* Android, iOS 16+ and macOS: a start or session that ends without a
  `disconnect()` says why. The reason arrives on the status stream as a
  `core_error`, ahead of the `disconnected` it ends in, as on Windows already;
  the others sent only `disconnected`, which a caller could report as nothing
  more than "stopped before it came up". On Android it is the core's error, or
  that the core's process died; on Apple it is the error the extension stopped
  with, which reads as text once the extension is built with vless-core 1.4.4.
  On Apple a session stopped without an error of its own, say from Settings,
  sends no reason, since the system keeps the last error across sessions.
* A server the system cannot resolve is looked up over DNS-over-HTTPS, at
  Cloudflare and Google by address, and dialled at the address found; TLS and
  the WebSocket still name the server. A network that blocks the server's
  domain by DNS failed every connect with "Unable to resolve host" before any
  tunnel existed. The fallback is asked only then: no answer within 3 seconds,
  or only a sinkhole address (`0.0.0.0`, loopback), or only IPv6 where the
  platform dials IPv4. A name the system resolves is left to the platform, as
  before. A `disconnect()`, `removeTunnelConfiguration()` or newer `connect()`
  during the lookup cancels the connect.

## 0.4.6

* Windows: a PC with IPv6 switched off through `DisabledComponents` connects.
  Its tunnel adapter gets no IPv6 interface, so every connect failed with
  "set addresses: Element not found". The tunnel now goes without IPv6 only
  when nothing else on the machine has it either, so none can go around the
  tunnel; otherwise the connect fails and names the interface that has IPv6.
  A tunnel up without IPv6 is reported lost if IPv6 turns up elsewhere later.
* Windows: Xray's SOCKS inbound gets a loopback port that UDP can bind as well
  as TCP. Windows can reserve a port for UDP alone (Hyper-V, WinNAT, WSL and
  Docker reserve ranges per protocol), so a connect could fail with
  "listen udp 127.0.0.1:…: bind".
* The core is `xray-v26.3.27-12` on Windows. Android stays on `-11` and Apple
  on `-10`, since nothing changed for them.

## 0.4.5

* Android: a connect that reaches a service which has just stopped now brings
  the tunnel up. The system's VPN binding can keep a stopped service alive for
  a moment, and a connect arriving then skipped `startForeground()` and was
  ignored: the connect hung, and Android killed the `:vless` process with
  `ForegroundServiceDidNotStartInTimeException`. A quick reconnect, as when
  switching servers, made this likely. Such a start now finds the service as a
  new instance would, and a stop no longer discards a start queued after it.

## 0.4.4

* Android: a start without a config no longer ends a live session. The system
  sends one when it starts the app's VPN itself, as Always-on VPN does when it
  is switched on; the service took it for a redelivered start and tore the
  tunnel down. It is now ignored while a session is up, and still stops the
  service when none is.
* The README and the manifest note that Android applies the service's
  Always-on opt-out to the whole app, and how a host overrides it.

## 0.4.3

* Windows: a tunnel that carries nothing no longer reports connected. Before
  it does, the core now sends a lookup through the tunnel adapter, the way the
  system's own traffic goes. The existing readiness probe resolves inside
  Xray and so could not see the adapter or the bridge behind it. A failure
  arrives on the status stream as "the tunnel adapter carries no traffic".
* Windows: the tunnel adapter keeps the routes Windows gives its address. The
  core assigned the address and then flushed the adapter's routes, which
  deleted them whenever Windows had already created them. A machine that
  reported a tunnel carrying nothing was in that state; whether it was the
  cause there is not established.
* The core is `xray-v26.3.27-11` on Windows and Android. Nothing changes on
  Android beyond the rebuilt library, and Apple stays on `-10`.

## 0.4.2

* The Xray access log is off. With a log section present and no `access` in
  it, Xray wrote a line per connection to stdout, naming its destination:
  into logcat on Android and into the debug output on Windows.
* Windows: a DNS policy rule left by a core that was killed is cleared when
  the app starts, when the core dies under a tunnel, and when the plugin shuts
  down. The rule points every lookup on the machine at a resolver inside the
  tunnel, and until now only the next connect removed a leftover -- which an
  app that must reach its API by name could never get to.
* Windows: the same rule is removed, and the core stopped, when the Windows
  session ends. A logoff, restart or shutdown terminates the app without
  running anything it would run on quit, so a machine shut down with a tunnel
  up came back with no DNS until the app was next opened.
* Windows: a core that exits on its own is reported on the status stream with
  its exit code, instead of as a bare `disconnected`, or as nothing at all
  when it died before answering a start.
* Windows: the core is launched by full path or not at all, inherits only its
  two pipes rather than every inheritable handle in the app, and is stopped
  together with anything it started. Its raw output, which includes each
  connection the bridge carries, reaches the debug output in debug builds
  only.
* Android: the core download is checked against a pinned SHA-256, as the
  Windows and Apple ones already were.
* The core is `xray-v26.3.27-10`. On Android and Windows its tun bridge no
  longer logs each connection's destination. On Windows its DNS policy rule
  is installed only once the tunnel carries traffic and does not survive a
  restart; a connect in flight gives way to a disconnect or to the app
  closing instead of running its eight-second check to the end; the tunnel
  keeps working across a change of network; and a tunnel whose adapter has
  gone is reported as an error and `disconnected`.
* CI builds the Android, iOS and macOS sides and runs the Kotlin and Swift
  tests, which ran nowhere before. The Windows job also tests the process
  handling around the core.

## 0.4.1

* Android runs the Xray core in its own process, `:vless`. The core and
  wireguard-go each carry a Go runtime, and two in one process is unsupported
  upstream (golang/go#65050): in a host that ships both, connecting WireGuard
  after VLESS had run killed the app with a SIGSEGV that left no tombstone,
  because Go replaces Android's crash handler. Apple was never affected, as
  each tunnel already has its own extension process there. The Dart API is
  unchanged.
* The host process is told at once when the tunnel's process is killed, rather
  than going on reporting `connected` for a tunnel that no longer exists.

## 0.4.0

* Windows support. The tunnel runs in a helper process, `vless_core.exe`,
  built from the same `vless-core` module as the Apple and Android cores, so
  one release tag pins every platform to the same Xray-core build. Packets
  reach it through a wintun adapter; addressing, routing and DNS are
  configured explicitly, because Windows has no `VpnService.Builder` or
  `NEPacketTunnelProvider` to do it.

## 0.3.3

* Pin the TLS ALPN to `http/1.1`. Xray's default offers `h2` first, and a
  supernode that accepts it makes the WebSocket upgrade impossible: TLS
  succeeds, the upgrade returns 400, and nothing is logged at warning level.
  The tunnel reported connected while carrying no traffic at all.

## 0.3.2

* Build against Flutter 3.47.9 and Dart 3.13, matching the consuming app. No
  behaviour change.

## 0.3.1

* IPv6 no longer reaches the client as "connected, then closed". The core
  drops it before its TCP stack can answer, so a browser falls back to IPv4
  instead of giving up on the site. Dual-stack pages failed only on a cold
  socket pool, which is why they broke in incognito and worked in a warm tab.
* Android is told to query a resolver inside the tunnel rather than
  `1.1.1.1`. Private DNS, opportunistic by default, was validating the
  advertised resolvers for DNS-over-TLS and then querying port 853, which no
  port-53 rule intercepts, so AAAA records reached the client anyway.

## 0.2.0

* `connect` takes an optional `dnsAddress`, which becomes the resolver that
  answers inside the tunnel. A host offering malware or adult-content
  filtering can now point the tunnel at a filtering resolver; omitting it
  keeps the previous Cloudflare pair.

## 0.1.0

* DNS no longer leaves the tunnel: the port-53 routing rule is scoped to the
  SOCKS inbound, so the built-in resolver's own upstream queries go through
  the proxy instead of a direct dial.
* A stop issued while a connect is still settling its preferences cancels it,
  rather than letting the tunnel come up afterwards.
* A label whose percent-escapes are not valid UTF-8 falls back to the raw text
  instead of rejecting the URI.

## 0.0.1

* VLESS over WebSocket + TLS on iOS and macOS, carried by a NetworkExtension
  packet tunnel provider.
* `VlessDart` API: `initialize`, `setupTunnel`, `connect`, `disconnect`,
  `isConnected`, `getVPNStatus`, `tunnelStatistics`, `statusStream`,
  `checkTunnelConfiguration`, `removeTunnelConfiguration`.
* IPv6 is captured by the tunnel so it cannot leak around it, and proxied
  rather than dropped; names resolve IPv4-only via the Xray config's
  `queryStrategy`.
* The tunnel engine lives in
  [vless-apple](https://github.com/mysteriumnetwork/vless-apple); this package
  is the control plane only.
