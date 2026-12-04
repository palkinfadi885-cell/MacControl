# Mac Control

A lightweight, native, offline control center for macOS.

**Minimal. Native. Offline.** · [简体中文](README.zh-CN.md)

`v0.1.0-alpha.1` is a source-only pre-release. Mac Control is a Swift/AppKit menu bar app with no third-party runtime dependencies, account requirement, or telemetry.

![Mac Control menu with KeyLight, Smart Sleep, and Battery Care enabled in the read-only fixture](docs/menu.png)
![Smart Sleep submenu in the isolated fixture](docs/smart-sleep.png)

*The menu is shown in the isolated read-only fixture. It uses the current Chinese UI.*

## Modules

| Module | What it does | Access |
| --- | --- | --- |
| KeyLight | Adjusts the built-in keyboard backlight and can dim it after idle time. | Input Monitoring for activity detection. Uses the private CoreBrightness framework to control the backlight. |
| Smart Sleep | Keeps a compatible MacBook awake with the lid closed while it has AC power. | Uses a root helper and the system-wide sleep switch through `pmset`. |
| Battery Care | Enforces a battery charge limit with hysteresis and can temporarily allow charging to full. | Uses a root helper and the private AppleSMC charging interface. The write path checks the model, OS build, and firmware. |

## Build from source

Use an Apple Silicon Mac and a Swift 6-capable Xcode or Command Line Tools installation.

```sh
swift test -c release
sh Scripts/build-release.sh
```

The build creates `.build/Mac Control.app` and matching development helper configurations under `.build/HelperConfigurations/`. To inspect the menu without hardware control, run:

```sh
".build/Mac Control.app/Contents/MacOS/MacControlHost" --benchmark-fixture
```

The fixture uses temporary settings and leaves hardware control disabled. The build script produces an ad hoc-signed local build by default. It builds the helper binaries without installing or registering them. This pre-release provides the source and no installer.

## Compatibility and known issues

- macOS 13.0 is the deployment target. Hardware checks were limited to a MacBook Pro with M4 Pro (Mac16,7), macOS 15.6 (24G84). Battery Care writes additionally require iBoot-11881.140.96. Other Apple Silicon models, Intel Macs, and other macOS builds remain unverified.
- Actual hardware observations were made on an earlier local build on that machine. The current alpha passed isolated regression tests, including recovery fault injection and combined power-event simulation. Its helper installation, removal, upgrade, and behavior across a system reboot were not tested on hardware. Production signing and notarization were not completed.
- Smart Sleep uses a global setting that can affect system sleep protections. Recovery uses saved state and readback. An ambiguous write, a crash during the write, an outside change, or a failed restore can leave sleep disabled and require manual verification.
- Battery Care can also leave a charging override requiring manual verification after an interrupted write or an unresolved ownership change. System charging policies can still suspend charging after the app releases its own limit. Avoid simultaneous charging or sleep controllers.
- Removing the app bundle alone leaves separately installed root helpers on the machine. Alpha users reviewing the privileged paths should account for the installed services and verify the machine’s original sleep and charging state before removing them.

## License

[MIT](LICENSE). Upstream references are recorded in [Project references](docs/references.md).
