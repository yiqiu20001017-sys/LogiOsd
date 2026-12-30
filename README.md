# LogiOsd

给罗技 MX Keys Mini 用的极简屏幕提示（OSD）：按 **Fn + Esc** 切换 Fn 锁定、以及按播放/暂停等媒体键时，弹一个提示小窗。

事件驱动，**不轮询**；空闲 0% CPU、内存 footprint ≈ 12 MB。

| Fn 锁定开启 | Fn 锁定关闭 | 媒体键 |
|---|---|---|
| ![](docs/fn0.png) | ![](docs/fn1.png) | ![](docs/media.png) |

## 为什么做这个

我有一把罗技 MX Keys Mini 和一只罗技鼠标，鼠标的按键映射一直用 [Mac Mouse Fix](https://github.com/noah-nuebling/mac-mouse-fix) 配。

装了官方 **Logi Options+** 之后（只是想给键盘用），它会把我的鼠标按键和滚轮全部抢走，Mac Mouse Fix 的映射全部失效。原因在协议层：Options+ 会用 HID++ 2.0 的 `0x1B04`（ReprogControls）把鼠标按键从设备端 divert 给它自己，Mac Mouse Fix 根本收不到那些按键事件。而 Options+ 没有"只关掉鼠标、保留键盘"的开关。

我真正想要的东西其实只有一个：**Logi Options+ 给键盘弹的那个小提示**——尤其是按 Fn+Esc 切换 Fn 锁的时候屏幕上跳出来的那个提示。为此我：

- 找过 GitHub 上的开源替代（最全的是 [OpenLogi](https://github.com/AprilNEA/OpenLogi) 和一批 Logi Options+ 替代项目）——它们都是完整的驱动替代品，同样要接管鼠标/钩事件，而且没有 Fn+Esc 的 OSD；
- 也试过轮询 HID++ 状态来检测 Fn 锁变化——每 0.4 秒发几轮 HID++ 读请求，虽能用，但为了这么个小功能一直定时唤醒，感觉不值；
- 最后找到真正的"事件"：**键盘在 Fn+Esc 切换时自己会发一条 HID++ 2.0 长报文**，完全不需要问它。

于是有了 LogiOsd：删掉 Options+，只留下这个功能，不碰鼠标，不做按键映射。

## 它做什么

| 事件 | 来源 | 行为 |
|---|---|---|
| **Fn + Esc**（Fn 锁切换） | HID++ 长报文（report ID `0x11`），feature `0x40a3` = FnInversionForMultiHostDevices | 弹「Fn 锁定已开启（F1–F12 作为功能键）」/「Fn 锁定已关闭（顶部按键为多媒体键）」 |
| 播放/暂停、上一曲/下一曲、快进/快退、停止、录音 | Consumer 报告（report ID `0x03`）里的标准 usage：`0xCD`、`0xB0–0xB7` | 弹对应的小窗（播放 / 暂停 / 下一曲……） |
| 音量 ±、静音、亮度 ± | 同上（`0xE9/0xEA/0xE2/0x6F/0x70`） | **不接管**，交给 macOS 原生 HUD |

除了 Fn 锁提示和那几个没有原生 HUD 的媒体键，其余什么都不做。

## 原理

### Fn + Esc

罗技键盘的 Fn 锁是固件状态。按 Fn+Esc 时，键盘会通过 HID++ 2.0 主动发一条非请求的长报文（vendor 报告 ID `0x11`，20 字节）：

```
11 FF 0C 00 00 01 01 01 ...
│  │  │  │  │  │  │  └─ caps
│  │  │  │  │  │  └──── default
│  │  │  │  │  └─────── state        0 = F1–F12，1 = 媒体功能
│  │  │  │  └────────── host index
│  │  │  └───────────── function/software id（0 = 主动广播）
│  │  └──────────────── feature index（0x40a3 在本机是 0x0c）
│  └─────────────────── device index（0xFF = 直连）
└────────────────────── report ID
```

启动时用一次 `root.getFeature(0x40a3)` 问出 feature 索引（回复里 payload[0] = 索引），之后**只等这条广播**，没有任何请求、轮询或定时器。

同样的报文结构 Logi Options+ 也是这么解的（`Feature40A3FnInversion::onFeatureReport`），所以这个格式有先例可循。

### 媒体键

键盘的 Consumer 报告（report ID `0x03`，5 字节）里是 16 位小端 usage，如 `03 CD 00 00 00` 就是 Play/Pause。

- 有原生 HUD 的（音量、静音、亮度）不处理；
- 没有的（播放/暂停、上一曲/下一曲、快进/快退、停止、录音）弹自绘 HUD。

### 资源

- 稳态：**无定时器**，仅挂一个 IOHID 输入回调。键盘报文到达时内核才唤醒进程。
- 空闲 CPU **0.0%**；内存 footprint **≈ 12–15 MB**（`ps` 的 RSS 显示 ~68 MB 是共享框架页）。
- 仅在设备尚未打开时（等输入监控权限 / 蓝牙未连接）有一个 2 秒重试，打开后立刻销毁。

## 安装

要求：macOS 12+、Xcode Command Line Tools（`swiftc`）、Logitech MX Keys Mini（`046d:b36a`）。

```sh
git clone https://github.com/yiqiu20001017-sys/LogiOsd.git
cd LogiOsd
./build-install.sh
```

脚本会：

1. 编译 `LogiOsd/main.swift` → `~/Applications/LogiOsd.app`（ad-hoc 签名）
2. 写 `~/Library/LaunchAgents/com.sakana.LogiOsd.plist`（登录自启、KeepAlive）
3. 加载 LaunchAgent

首次运行需要在 **系统设置 → 隐私与安全性 → 输入监控** 里打开 `LogiOsd`。
授权后不用重启：程序每 2 秒重试打开设备，成功即停（日志 `~/Library/Logs/LogiOsd.log` 出现 `device opened`）；如没反应可 `launchctl kickstart -k gui/$(id -u)/com.sakana.LogiOsd`。

日志在 `~/Library/Logs/LogiOsd.log`，每次事件一行，可用于确认是否收到报文。

## 适配其他型号

目前只匹配 `vendor 0x046D / product 0xB36A`（MX Keys Mini）。改成你的型号的 product id 即可，见 `KeyboardMonitor.start()` 里的匹配字典。Fn 锁特性按 `0x40a3` → `0x40a2` 顺序探测，广播解析假设与 MX Keys Mini 相同的负载布局（host, state, default, caps），其他键盘若字段偏移不同需要抓一次报文核对。

## 已知限制

- 只支持 Fn 锁 + 标准 Consumer 媒体键；Options+ 的专属功能（Emoji 键、听写键、麦克风静音、Smart Actions、Flow 等）不在范围内。
- 如果键盘当前有别的程序（如 Logi Options+、Karabiner-Elements）独占地 seize 了设备，本程序打不开键盘；日志里会看到 `device open ret=...`。
- 输入监控授权跟随二进制签名：重新编译后需要在系统设置里重新勾选一次（或 `tccutil reset All com.sakana.LogiOsd` 后重启程序）。
- 音量/静音/亮度仍用 macOS 原生 HUD，不与本工具冲突；如果你想让它们也换成自绘小窗，可以在 `contentForMediaUsage` 的映射表里加上对应 usage，并把默认分支里对这几个值的忽略去掉。

## 卸载

```sh
launchctl bootout gui/$(id -u)/com.sakana.LogiOsd
rm -f ~/Library/LaunchAgents/com.sakana.LogiOsd.plist ~/Library/Logs/LogiOsd*.log
rm -rf ~/Applications/LogiOsd.app
tccutil reset All com.sakana.LogiOsd
```

## 文件

```
LogiOsd/main.swift     # 全部逻辑：HID++ 监听 + 自绘 HUD（AppKit）
LogiOsd/Info.plist     # LSUIElement 应用
build-install.sh       # 构建 + 安装 + LaunchAgent
docs/                  # HUD 截图
```

## License

MIT
