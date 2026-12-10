# ipFeat engine trial

This module builds a standalone loopback SOCKS5 client for TCP. It supports direct connections, explicit rejects and Shadowsocks outbounds. It does not install a network service, change routes, or use the managed TUN.

## Build and run

Run from this directory with Go 1.25.5 or newer.

```sh
go test ./...
go build -tags with_utls,with_quic -o ipfeat-engine ./cmd/ipfeat-engine
```

Use `ipfeat-engine.exe` as the output name on Windows. To import a QR profile exported by ipFeat, supply snapshots of the QR frames or their decoded text. This trial accepts the Shadowsocks and direct subset of the exported profiles.

```sh
./ipfeat-engine import-qrs -output profile.json -image frame1.png -image frame2.png
./ipfeat-engine import-qrs -output profile.json < frames.txt
./ipfeat-engine run -profile profile.json
```

For a single-frame profile pass one image. Animated profiles need enough frames to reconstruct the profile. The output contains server credentials. Configure an individual application to use `127.0.0.1:1080` as its SOCKS5 proxy.

To add the isolated macOS trial switch, bundle the compiled engine with `IPFEAT_NATIVE_ENGINE=/absolute/path/to/ipfeat-engine ./scripts/build-app.sh` from the repository root. Under **sing-box → Экспериментальный движок ipFeat**, choose a Shadowsocks server and turn on the trial. The switch starts on a separate loopback port and leaves the managed engine running. For automatic QR compatibility tests, set the same variable when running Swift tests.

The Linux, Windows and Android command-line builds use the same module. The Android build is a command-line executable, not an APK. The system TUN mode described below is specific to macOS. The command-line clients use the portable profile. Application attribution and request windows belong to the macOS system mode.

## Experimental macOS system mode

In a macOS bundle that includes `ipfeat-engine`, **sing-box → Системный движок** selects the managed backend. The default is sing-box. Enabling ipFeat requires an existing healthy service, a configured IPv4 DNS resolver, and a compatible policy with direct, Shadowsocks, VLESS (including Reality/Vision), VMess, Trojan, Hysteria2, or AnyTLS outbounds. The system engine loads the same live application, child command, and IP/domain policy as patched sing-box and uses the same route prompt windows. The switch rejects unsupported protocols or settings referenced by the active rules before restarting the service. The existing client outbound JSON supplies protocol, transport, and TLS settings. The binary links the pinned sing-box outbound packages for those protocols. ipFeat continues to own the TUN, DNS, route selection, and prompt windows.

The macOS system mode uses a TUN for TCP and UDP and forwards DNS over UDP or TCP. Live policy updates are loaded atomically without restarting the TUN. The existing prompt window confirms a saved route after the native engine acknowledges that policy revision. The supervisor returns to sing-box if the native TUN does not become ready, its process exits, or the underlying base configuration changes. Switching backends restarts the managed connection.
