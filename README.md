# Black Remote

Open the other Mac from your menu bar and work in a full-screen Space. Keep a build running on a desktop, check it from a laptop, then switch back to the laptop from the desktop. Either Mac can control the other.

**Source release · 0.7.2 (63) · Apple silicon · macOS 15+**

Black Remote connects **one pair of Macs** over a private IPv4 network. You can switch direction between sessions. There is no device directory, cloud account, or relay service bundled with the app. For access away from home, put both Macs on a private network such as Tailscale.

## What travels over the connection

- **Desktop.** ScreenCaptureKit captures the desktop. VideoToolbox encodes HEVC, and Metal presents it on the other Mac. When only part of a frame changes, the sender can describe a scroll and send the changed regions instead of another video frame.
- **Input.** The viewer forwards keyboard events, modifiers, pointer movement, drag operations, two-axis scrolling with momentum, and pinch gestures. Try panning a canvas with two fingers and pinching around the pointer.
- **Sound.** Remote system audio plays locally while remaining audible on the source Mac. The optional Core Audio driver lets a remote application request the viewer’s microphone during a session.

## Build a pair

Use a Mac with an up-to-date macOS SDK, Swift, Clang, Python 3 and the command-line tools included with Xcode. The code targets macOS 15 on arm64. A recent SDK may be needed even when targeting an older OS.

Build outside iCloud Drive or other synced folders. To keep signed products outside a synced checkout, set `BLACK_REMOTE_PRODUCTS` to a local directory before building.

1. Choose two stable, distinct private IPv4 addresses. **Black** and **White** are role names. You don't have to rename either Mac.
2. From a checkout, run the following with your own addresses. The example assumes both machines are on the same private LAN.

```sh
git clone https://github.com/rshumilov/black-remote.git
cd black-remote
BR_BLACK=10.20.30.10 BR_WHITE=10.20.30.11 ./build.sh
```

The build accepts RFC 1918 or Tailscale-range IPv4 addresses. Each app binds to its configured local address and expects the other address as its peer. The two addresses go into the built apps’ Info.plist files. **Do not publish your built pair.** Rebuild both apps if the addresses change.

| Install on | Copy from build/Apps into ~/Applications | Menu command |
| --- | --- | --- |
| Black | Black Remote Host.app | Connect to White |
| White | Black Remote.app | Connect to Black |

The default build uses ad hoc signing for local development. For regular use, build both apps with the same Apple signing identity by setting `BLACK_REMOTE_SIGN_ID` to the identity's certificate fingerprint before running the build. The project does not ship a notarized installer. Rebuilds with a different signing identity can require fresh macOS permissions.

## First connection

1. Launch both apps. On Black, choose **Allow White to Connect**. Grant the requested screen recording, Accessibility and Input Monitoring permissions on the Mac you intend to control. Follow any macOS restart prompt for the app.
2. On White, choose **Connect to Black**. Enter the pairing code shown on Black over a trusted channel. Treat it as a password. Both ends store the pair in their local macOS Keychains.
3. Choose **Disconnect** to finish. To go the other way, allow incoming connections on White, grant its permissions, then choose **Connect to White** on Black.

Only one direction is active at a time. A paired app in ~/Applications can register as a login item and resume listening when you sign in. **Stop Sharing** stops incoming connections for the current run. Use **Forget** in Sharing Settings on both Macs to revoke the pair. Disable the login item in System Settings if you don't want it to start at login.

## Locking and reconnecting

While the remote Mac is locked, the app keeps the authenticated connection when the network remains available. It clears the displayed desktop and suspends media and input. On White, **Unlock Black…** opens Apple's Screen Sharing app for a separate system login if Screen Sharing has already been enabled on Black. Return to Black Remote and choose **Resume** after unlocking.

Black Remote runs in your user session. A reboot before the first user login is different from locking an existing session. Neither preboot access nor automatic FileVault unlock is included.

## Development

```sh
./test.sh
./hold.sh
```

The first command checks state, codecs, region reconstruction, gestures and startup rules. The second exercises session transitions over loopback. These checks do not establish performance on a particular Wi-Fi or mobile connection.

Read [How frames move](ARCHITECTURE.md) for the transport and rendering design, [Microphone forwarding](MICROPHONE.md) for the optional driver, and [Security](SECURITY.md) before enabling remote access.

[MIT license](LICENSE)
