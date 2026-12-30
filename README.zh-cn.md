# AwayLatch

AwayLatch 是一个 macOS 菜单栏工具，在监控的蓝牙低功耗设备离开时锁定 Mac。Apple Watch、iPhone 等设备都可以作为监控对象。

[English](README.md)

## 安装

需要支持蓝牙低功耗的 Mac 和 macOS 15.6 或更高版本。

1. 从 [GitHub Releases](https://github.com/LFGN-S/AwayLatch/releases) 下载 `AwayLatch-macOS.zip`。
2. 解压 ZIP，把 `AwayLatch.app` 拖到「应用程序」，然后双击打开。

### 首次打开时的 Gatekeeper 提示

下载包使用本机签名（ad hoc），未经 Apple 公证。首次打开时，macOS 可能提示无法验证开发者，或 Apple 无法检查 App 是否包含恶意软件。

如果你确认下载包来自本项目的 GitHub Releases 且未被修改，关闭提示，然后前往「系统设置」→「隐私与安全性」，在「安全性」下点按「仍要打开」。按系统提示认证并确认打开。该按钮在尝试打开后约一小时内可用，授权只针对该 App。 [Apple 官方说明](https://support.apple.com/zh-cn/102445)

## 使用

首次启动时允许蓝牙访问。允许通知后，AwayLatch 可以告知是哪台设备触发了锁屏。

打开菜单栏中的「监控设备」，勾选一台或多台附近设备。菜单默认列出 macOS 报告的已配对设备。打开「显示其他附近设备」可以查找更多设备。已选设备信号丢失时仍会显示在列表顶部。

「名称匹配」表示附近只有一台设备与配对列表中的一项同名，仅供识别参考。AwayLatch 按蓝牙 UUID 保存选择。遇到多台同名设备时，打开「显示其他附近设备」，可用名称旁的短标识区分。

菜单跟随 macOS 的首选语言，默认回退到英文。

## 从源码构建

2.3.2 版使用 Xcode 27.3 构建。测试其他构建版本前，请先退出已运行的 AwayLatch。

1. 克隆仓库并打开工程。

   ```sh
   git clone https://github.com/LFGN-S/AwayLatch.git
   cd AwayLatch
   open AwayLatch.xcodeproj
   ```

2. 选择 **AwayLatch** 方案和 **My Mac**，然后选择 **Product → Run**。

## 设置

| 选项 | 行为 |
| --- | --- |
| 锁屏信号阈值 | −60、−65、−70、−75、−80 dBm，默认 −70 dBm。数值越接近零，要求的信号越强。子菜单保留「关闭自动锁屏」。 |
| 离开确认时间 | 10、60、120、180、300 秒，默认 10 秒。10 秒档连续扫描，其余档位在条件允许时分段扫描。 |
| 用屏幕保护程序锁屏 | 启动屏保，要求密码的时间由 macOS「锁屏」设置控制。关闭此项时直接请求锁屏。 |
| 登录时启动 | 显示系统登记状态。需要批准时可点按进入系统设置。 |
| 锁屏历史 | 查看最近 14 天的自动锁屏结果，或在访达中打开日志目录。 |

升级时保留已选设备、仍然支持的档位及「关闭自动锁屏」状态。旧的数值档位迁移到最近的可用值，时间等距时取较短的一档。例如原来 90 秒会变成 60 秒，600 秒会变成 300 秒。

## 设计说明

### 设备与信号

[LEDeviceInfo.swift](AwayLatch/LEDeviceInfo.swift) 用系统配对地址在内存中合并重复行，保留地址不同的同名设备。[BLE.swift](AwayLatch/BLE.swift) 按 Core Bluetooth UUID 合并广播发现结果和系统已连接的设备，查询设备信息、电池和人机接口服务。系统配对地址只用于配对列表去重，监控选择始终绑定 UUID。

某些鼠标连接后会停止广播。「已连接」表示系统连接存在，只有拿到有效的信号强度读数才可能就绪。应用只对已勾选且适合建立连接的外设请求本地连接。连接读取每 2 秒一次，失联观察窗口为 4.5 秒，读取超时会回退到广播。仅有配对记录且没有可用 BLE 标识的设备无法勾选。

### 每台设备独立确认离开

1. **等待靠近。** 首次启动、解锁、唤醒和设备返回时，单次有效读数达到所选阈值即可就绪。例如设定 −70 dBm 时，−70 和 −62 dBm 都合格。仅勾选设备不会触发锁屏。
2. **已就绪。** 信号强度使用最近最多 5 条有效读数平滑，长时间中断前的旧读数会被清除。连续监听时，低于阈值与未收到信号共用一次离开确认。两者来回切换不会无限推迟截止时间。
3. **取消或触发。** 恢复合格信号只取消本设备的确认。任一已就绪设备确认离开即请求锁屏。多台同时离开合并为一次请求。解锁后保留选择，所有设备分别重新确认，仍然缺席的设备不会反复触发。

例如 A 离开触发锁屏，解锁后只有 B 达到阈值，B 可独立触发下一次锁屏。A 返回并达到阈值，两台设备便再次独立监控。

### 扫描与功耗

稳定时每隔确认时间的四分之一开始一轮扫描。120 秒档每 30 秒开扫一次。窗口根据连续监听的广播间隔估算，排除首次出现前的等待，孤立的异常长间隔需要重复出现才能改变估计。全部广播目标都合格时可提前停扫。尚未就绪的设备利用相同窗口等待返回，暂时缺席不会单独导致持续开扫。窗口之间的短暂返回可能无法检测到。

只有已就绪设备才累计失败。完整窗口没有合格读数计一次失败，连续三轮失败后切换到连续监听。确认期从该设备**首个失败窗口的开扫时刻**算起，并留足两个窗口的连续监听。分段采样及其末段确认可用单条达到 −60 dBm 的强读数，或至少两条读数的合格平滑值。首次就绪始终使用用户选定的阈值。

初次寻找设备、窗口放不下或打开「监控设备」子菜单时使用连续扫描。仅有主动连接读数且没有待发现目标时会停扫。设备行展示快照，界面不为刷新信号额外开扫。锁屏、睡眠、用户会话切出或关闭自动锁屏时暂停后台监控。手动打开设备子菜单仍可发现设备。

### 系统锁屏与本地记录

[AppDelegate.swift](AwayLatch/AppDelegate.swift) 协调监控、锁屏和菜单。屏保启动与系统确认锁屏分开处理。约 2 秒仍未确认或启动失败时，等 1 秒再检查，最多补试一次。屏保已运行时避免重复启动。所有触发设备都返回或监控停止时取消待处理请求。直接锁屏最多等待 10 秒，屏保模式最多等待 65 秒，期间可接收迟到的系统通知。仅确认后发送一次成功通知。「未确认锁屏」表示在期限内未取得确认。

[ActivityLog.swift](AwayLatch/ActivityLog.swift) 在本机用户的应用支持目录下维护 `AwayLatch/Logs`。诊断日志记录状态变化，用进程内短标识区分设备。锁屏历史记录时间、设备显示名、原因、结果和重试情况。两类记录均滚动保留 14 天，启动、唤醒、读取历史时清理，正常监控时复用已有自检约每小时检查一次。应用退出期间的过期数据会在下次启动时清理。应用不上传这些文件，macOS 统一日志由系统管理。

重复启动时保留已经运行的实例。主动退出需要身份验证，系统关机或重启时豁免。

## 从 BLELock 迁移

先退出并移除 BLELock，再打开 AwayLatch。AwayLatch 首次启动时会导入已选设备和锁屏设置。macOS 可能会再次请求蓝牙和通知权限。

## 打包发布版

在仓库根目录运行以下命令。Release 使用工程内的 ad hoc 签名，生成支持 Apple 芯片和 Intel 的通用版本。

```sh
xcodebuild -project AwayLatch.xcodeproj -scheme AwayLatch \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/DerivedData 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build &&
ditto -c -k --norsrc --qtn --keepParent \
  build/DerivedData/Build/Products/Release/AwayLatch.app build/AwayLatch-macOS.zip
```

将 `build/AwayLatch-macOS.zip` 上传为 GitHub Release 附件。

## 致谢与许可证

AwayLatch 基于 Shawn Rain 的 BLELock，BLELock 基于 Takeshi Sone 的 BLEUnlock。 [BLELock](https://github.com/ShawnRn/BLELock) · [BLEUnlock](https://github.com/ts1/BLEUnlock)

采用 MIT 许可证。 [LICENSE](LICENSE)
