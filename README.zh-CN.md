# Mac Control

轻量、原生、离线的 macOS 控制中心。

**Minimal. Native. Offline.** · [English](README.md)

`v0.1.0-alpha.1` 是仅提供源码的预发行版。Mac Control 使用 Swift 和 AppKit，运行在菜单栏，无第三方运行时依赖、账户要求或遥测。

![Mac Control 菜单，展示隔离只读模式下的 KeyLight、Smart Sleep 和 Battery Care](docs/menu.png)
![隔离只读模式下的 Smart Sleep 子菜单](docs/smart-sleep.png)

*截图使用隔离只读模式。*

## 功能

| 模块 | 功能 | 权限与实现 |
| --- | --- | --- |
| KeyLight | 调节内置键盘背光，支持空闲后调暗。 | 检测活动需要输入监控。调节背光使用私有 CoreBrightness 框架。 |
| Smart Sleep | 让符合条件的 MacBook 在连接电源时合盖保持唤醒。 | 通过 root helper 调用 `pmset`，改变系统全局休眠开关。 |
| Battery Care | 设定带回差的充电上限，也可以临时允许充满。 | 通过 root helper 使用私有 AppleSMC 充电接口。写入前校验机型、系统构建和固件。 |

## 从源码构建

使用 Apple Silicon Mac 和支持 Swift 6 的 Xcode 或命令行工具。

```sh
swift test -c release
sh Scripts/build-release.sh
```

构建得到 `.build/Mac Control.app` 和 `.build/HelperConfigurations/` 下的配套开发配置。可用以下命令在隔离环境查看菜单：

```sh
".build/Mac Control.app/Contents/MacOS/MacControlHost" --benchmark-fixture
```

隔离模式使用临时配置，硬件控制关闭。构建脚本默认生成本机 ad hoc 签名产物，只构建 helper，不安装或注册服务。本次预发行版只提供源代码。

## 兼容性与已知问题

- 部署目标为 macOS 13.0。硬件验证仅覆盖 M4 Pro MacBook Pro（Mac16,7）及 macOS 15.6（24G84）。Battery Care 的写入另外要求 iBoot-11881.140.96。其他 Apple Silicon 机型、Intel Mac 及其他系统构建未经验证。
- 硬件观察来自该设备上较早的本机版本。当前 Alpha 已通过隔离回归，包含恢复故障注入与双模块电源联动模拟。当前版本的 helper 安装、卸载、升级及系统重启未完成实机验收，正式签名和公证亦未完成。
- Smart Sleep 使用系统全局设置，可能影响系统休眠保护。写入结果不明确、写入过程中崩溃、检测到外部修改或恢复失败时，系统可能仍处于禁睡状态，需要人工核对。
- Battery Care 在写入中断或归属不明确时也可能遗留停充状态。模块释放限充后，系统充电策略仍可能暂停充电。避免多个工具同时控制充电或休眠。
- 仅移除 App 会留下单独安装的 root helper。审阅特权控制路径时，应把服务本身纳入检查，并在移除服务前核对原有休眠和充电状态。

## 许可证

[MIT](LICENSE)。上游参考见[项目来源](docs/references.md)。
