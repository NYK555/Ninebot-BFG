# Ninebot-BFG（iOS）

九号车辆 BFG 计量模块电量校准工具的 **iOS / Swift** 实现。第三方，与九号官方无关。

原工程是 Android 的 `SourceCode-v5.0.35`。本仓库把它移植到 Swift，作为可独立构建的 iOS App。

---

## 来源溯源

```
极光枫叶good（原始作者）
  └─ sunce66666666/Ninebot-BFG-Calibration（研究项目，最早在 GitHub）
        └─ commit 3fe767e1  ← v5.0.35 Android 源码快照
              ├─ deepplayer/BFGCalibration（Android 源码归档，1192 文件）
              ├─ Corpse-zhao/BFGCalibration（Android 源码 + CI 编 APK）
              └─ QL2007na-hue/BFGCalibration（另一份 iOS 移植）
                    ↓ 本仓库基于同一份 Android 源码独立移植
              NYK555/Ninebot-BFG（本仓库）
```

核心协议逻辑取自 `deepplayer/BFGCalibration` 的
`app/src/main/java/com/bfgtools/calibration/core/`，逐文件移植到 Swift。

---

## 这个移植做了什么

按代码量计，原工程约 **60% 无法移植**——BlackBox 应用虚拟化、root 直读九号数据库、
跨 App 读私有数据库，这些在 iOS 上不是「难」，是平台层面不存在实现路径。

**但核心价值 100% 保留**：BLE 配对、加密协议、寄存器读写、写入风控。

关键事实是**配对流程本身是自足的**（现场生成密钥 + 车端按键确认），
九号数据库只是「跳过按键」的捷径。所以凭据获取那一半直接砍掉，
改用系统钥匙串保存本 App 自己协商的密钥——反而比 Android 版更好
（Android 版密钥仅存内存，冷启动即失效）。

| | Android | iOS |
|---|---|---|
| 凭据来源 | 读九号 App 数据库（root / 虚拟容器） | 本 App 自行配对协商 |
| 凭据存储 | 仅进程内存，冷启动失效 | 系统钥匙串，跨启动有效 |
| 需要 root | 是（或虚拟化容器） | 否 |
| 设备身份 | MAC 地址 | 14 位 SN（CoreBluetooth 不暴露 MAC） |

---

## 目录

```
Sources/BFGCore/         可移植核心（加密 / 协议 / 策略 / 编排）
Sources/BFGSimulator/    车辆端模拟器 + 环回传输（无需真车即可测试）
Sources/bfgdemo/         命令行演示（Linux/macOS 可跑）
Tests/BFGCoreTests/      标准向量 + 字节级 + 端到端测试
ios/BFGCalibration/      iOS 应用层（CoreBluetooth / Keychain / SwiftUI）
ios/project.yml          XcodeGen 工程定义
.github/workflows/       CI：Linux 跑测试 + macOS 编译 + 自动 Release
```

---

## 快速开始

### 跑核心测试（Linux / macOS）

```bash
# 需要 Swift 6.0 工具链
swift test
```

加密用 NIST FIPS-197 / SP 800-38A 向量验证，SHA-1 用 RFC 3174 向量验证，
协议层用字节级断言与 Android 原版逐字段比对。

### 跑命令行演示（无需真车）

```bash
swift run bfgdemo
```

会用环回传输跑一遍完整的 **配对 → 读取 → 写入** 流程，验证加密链路和状态机。

### 构建 iOS App（需要 macOS）

```bash
brew install xcodegen
cd ios
xcodegen generate --spec project.yml
open BFGCalibration.xcodeproj
```

或直接推到 GitHub，让 `.github/workflows/ios.yml` 在 macOS runner 上编译，
打 `v*` tag 自动产出未签名 `.ipa` 挂到 Releases。

### 自签安装

下载 Releases 里的 `BFGCalibration-unsigned.ipa`，用
[AltStore](https://altstore.io/) / [Sideloadly](https://sideloadly.io/) / Xcode 自签安装。

---

## 验证状态

| 层 | 状态 |
|---|---|
| 加密（AES-128 / SHA-1） | ✅ NIST / RFC 标准向量验证 |
| 协议帧格式 | ✅ 字节级断言，与 Android 逐字段比对 |
| 策略层（Profile 表 / 容量解析 / 写入风控） | ✅ 与 Android 原版逐项比对 |
| 端到端流程（配对 → 读 → 写） | ✅ 模拟器覆盖，加密链路真正跑通 |
| iOS 应用层 | ⚠️ 由 CI 的 macOS runner 编译验证；行为需真机 |
| 真机 BLE 通信 | ❌ **未验证，需真车 + 真机** |

### 已知移植差异（CoreBluetooth 硬限制）

1. **拿不到 MAC 地址** → 改用 14 位 SN 作为设备身份主键。SN 广播在 BLE 设备名里，公开可得。
2. **没有 `requestMtu`** → 用 `maximumWriteValueLength(for:)` 取实际上限后分片写入。
3. **拿不到原始广播字节** → 改为匹配广播名（正则 `^[A-Za-z0-9]{14}$`）。

---

## 安全与风险

- 本 App 不碰任何其他 App 的数据（Android 版靠 root 读九号数据库，iOS 版不需要）。
- 新配对会覆盖车端**单一**的 BLE 密码槽，因此九号官方 App 可能需要重新配对。
- 仪表盘配置写入存在已知损坏案例：可能导致计量模块损坏、车辆无法启动或显示异常。
  备份原参数不保证可以恢复。**写入前 App 会要求二次确认**（30s 仪表盘 / 3s 计量模块）。
- `N` 开头的序列号只读，App 会拒绝写入。
- App Store 上架几乎不可能过审，自签 / TestFlight 内部测试是现实路径。

## 许可证

Apache License 2.0，见 [`LICENSE`](LICENSE)。
