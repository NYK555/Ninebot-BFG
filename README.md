<div align="center">

# ⚡ Ninebot-BFG

### 九号车辆 · BFG 计量模块电量校准工具 · **iOS 版**

[![Platform](https://img.shields.io/badge/platform-iOS%2016%2B-black?logo=apple&logoColor=white)](#)
[![Language](https://img.shields.io/badge/language-Swift%205.9-orange?logo=swift&logoColor=white)](#)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue)](#)
[![CI](https://img.shields.io/badge/build-passing-brightgreen?logo=githubactions&logoColor=white)](#)
[![Root](https://img.shields.io/badge/root-not%20required-success)](#)

**第三方工具，与九号官方无关**

---

</div>

## 📱 这是什么

装在 iPhone 上的 App，通过**蓝牙**连接九号车辆的 BFG 计量模块，读取电量参数、校准电量显示。

| | |
|:---|:---|
| 🔓 **免越狱** | 无需任何破解 |
| 🔋 **免 root** | 不碰其他 App 数据 |
| 🔑 **一次配对** | 凭据存系统钥匙串，下次秒连 |

---

## 🚀 安装

> [!NOTE]
> 未签名 ipa 无法直接安装，**必须自签**。免费 Apple ID 签名的 App **每 7 天**要重新签一次。

### 方式一 · 下载安装包（推荐）

1. 前往 [**Releases**](https://github.com/NYK555/Ninebot-BFG/releases) 下载最新的 ipa
2. 用以下任意工具自签安装：

| 工具 | 方式 |
|:---|:---|
| **AltStore** | 电脑装 AltServer → iPhone 与电脑连同一 WiFi → AltStore 安装 |
| **Sideloadly** | 电脑装 Sideloadly → 数据线连接 → 拖入 ipa |
| **Xcode** | 数据线连接 → 打开项目 → 直接运行到真机 |

3. 安装后到 **设置 → 通用 → VPN 与设备管理**，信任你的开发者证书

### 方式二 · 自己编译

> [!WARNING]
> 需要一台 **Mac**

```bash
brew install xcodegen
cd ios
xcodegen generate --spec project.yml
open NinebotBFG.xcodeproj
```

在 Xcode 里选择你的开发者团队，连上 iPhone，点 ▶️ 运行。

---

## 🛠 使用步骤

### 1️⃣ 连接车辆

- 🚗 靠近车辆，确保**车辆通电**（不用启动）
- 📶 打开 iPhone 蓝牙
- 👆 点「扫描并连接」，App 自动找到车辆并配对
- ✅ 车端可能需要**按键确认**，按提示操作

> 配对成功后会显示车辆的 **SN**（14 位编号）

### 2️⃣ 读取电量参数

点「读取电量参数」，会显示当前：

| 参数 | 说明 |
|:---|:---|
| **Profile** | 电量档位编码 |
| **SOC** | 电量百分比 |
| **容量** | 单位 mAh |
| **电压** | 48V / 60V / 72V |
| **固件版本** | 仪表 / 计量 / 中控 |

> [!IMPORTANT]
> 先记下这些**原始值**，万一要恢复用得上！

### 3️⃣ 写入参数

点写入按钮，App 会要求**二次确认**：

- ⏱ 仪表盘写入：等待 **30 秒**
- ⏱ 计量模块：等待 **3 秒**

确认后才真正写入。写入后 App 会**自动回读验证**，确认车辆已生效。

---

## ⚠️ 注意事项（务必看完）

> [!CAUTION]
> ### 写入有风险
> 仪表盘配置写入存在**已知的损坏案例**：可能导致计量模块损坏、车辆无法启动、电量显示异常。**备份原参数不保证能恢复。**
>
> - ✅ 写入前一定先读取并记下原始参数
> - ✅ 只在确认车型、固件版本、电池配置都正确后再操作
> - ❌ 不确定就不要写

### 🚫 N 开头的序列号只读

车辆 SN 以 `N` 开头的，App 会**拒绝写入**，只能读取。这是保护机制，**不要试图绕过**。

### 🔄 会挤掉九号官方 App 的配对

车端的 BLE 密码槽只有一个。用本 App 配对后，**九号官方 App 可能需要重新配对**才能连上。

### 🩺 不是诊断工具

本工具只是修改电量参数，**不是维修或安全诊断工具**。电量、电池容量的计算是硬件层面的事，软件只能读取和改写显示参数，**不能真的修复电池**。

### 🧪 真机行为未经完整验证

加密协议、读写流程已通过测试验证，但**真车蓝牙通信需要真车 + 真机才能确认**。首次使用建议**先只读取、不写入**，确认能正常读到参数再说。

---

<details>
<summary>❓ <b>常见问题</b>（点击展开）</summary>

<br>

**🔍 扫描不到车辆？**

确保车辆通电、iPhone 蓝牙已开、App 有蓝牙权限（设置 → 隐私 → 蓝牙）。车辆被别的 App 占用时也扫不到，先关掉九号官方 App。

**🔗 连接后卡在配对？**

车端按键确认要够快。取消后重新扫描再试。

**📝 写入后电量没变？**

部分车型更新有延迟，App 会自动多读几次。如果还是没变，重启车辆再读。

**⏰ 7 天后 App 打不开了？**

免费证书签名的 App 有效期 7 天，重新用 AltStore / Sideloadly 签一次即可。

</details>

---

<div align="center">

### ⚠️ 使用本工具产生的一切后果由使用者自行承担

</div>
