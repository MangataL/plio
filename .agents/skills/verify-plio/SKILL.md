---
name: verify-plio
description: 驱动 macOS 原生 Plio.app 的真实桌面验收，包括剪贴板捕获、面板搜索和粘贴、拖拽、设置以及空载资源检查。用于发布验收和桌面回归。
---

# Plio 桌面验收

先读仓库根目录的 [AGENTS.md](../../../AGENTS.md) 和[功能地图](features/README.md)。在已解锁的前台 macOS 登录会话中独占操作桌面与通用剪贴板。关闭其他 Plio 实例。运行期间暂停用户键鼠、远程输入与剪贴板同步操作，尤其不要复制个人数据。

## 启动（Launch）

从仓库根目录执行下列命令。第一条构建和验签，同时运行仓库的真实拖拽门禁。若原生测试阻塞打包，保存首个失败证据，再单独执行第二条为其余场景构建同一检出的签名包。

```sh
./scripts/check.sh --native-drop
./scripts/build-macos-app.sh
```

```sh
.agents/skills/verify-plio/scripts/verify capture
.agents/skills/verify-plio/scripts/verify paste
.agents/skills/verify-plio/scripts/verify fallback
.agents/skills/verify-plio/scripts/verify manual
```

运行方式分别从独立空目录冷启动 `dist/Plio.app/Contents/MacOS/Plio --data-dir "$(mktemp -d)"`，为本次实例设置独立 `TMPDIR`。就绪要求是受验证的应用 PID 已注册到当前桌面，隔离 SQLite 配置表已初始化且历史为空。测试数据随后通过独立前台测试 App 和真实系统剪贴板进入 Plio。应用未授权时仍可运行 `capture`。

## 自检（Doctor）

```sh
.agents/skills/verify-plio/scripts/verify doctor
```

这一模式只观察环境与构建包。检查签名、检出 SHA 与可执行文件摘要，持续约一秒采样 `CGSessionCopyCurrentDictionary()`、锁屏字段、最前方应用、`AXIsProcessTrusted()`、`CGPreflightPostEventAccess()` 和 Plio PID。缺少有效桌面会话、锁屏、登录窗口在前台或出现外部 Plio 实例时停止驱动。各运行模式启动后都会再运行 Doctor，并核对实例 PID。

辅助功能报告属于启动该命令的进程。真实键盘、指针要求驱动的 `CGPreflightPostEventAccess=true`。终端宿主无法取得这一权限时，用 Launch Services 启动带独立标识的图形驱动。首次构建后执行 `request`，在系统设置中授权 `dist/PlioVerifyDriver.app`，随后执行 `doctor`。

```sh
.agents/skills/verify-plio/scripts/desktop-driver prepare
.agents/skills/verify-plio/scripts/desktop-driver request
.agents/skills/verify-plio/scripts/desktop-driver doctor
.agents/skills/verify-plio/scripts/desktop-driver gate
.agents/skills/verify-plio/scripts/desktop-driver fallback
.agents/skills/verify-plio/scripts/desktop-driver paste
.agents/skills/verify-plio/scripts/desktop-driver journeys [CASE]
.agents/skills/verify-plio/scripts/desktop-driver pinboards [CASE]
```

`gate` 从图形驱动执行仓库原样 `./scripts/check.sh --native-drop`。门禁和桌面命令依次运行。真实自动粘贴要求 Plio 有辅助功能权限。独立权限降级用例将同一个构建包复制到临时目录，换用专属 bundle ID 并重新签名，通过 Launch Services 启动。开发版保留原辅助功能授权。若这个测试身份已获授权，需先核对 Doctor 和权限页状态。所有场景均使用独立 `--data-dir` 和 `TMPDIR`。

## 驱动（Drive）

- `capture` 运行 E2E-01/02 的真实剪贴板捕获及去重提顶证据，并采量 E2E-12 资源与清理。CopySource 和 PasteTarget 是单独的 AppKit 进程与 bundle ID。
- `paste` 先完成 `capture`，再向 WindowServer 投递 `⇧⌘V`、`Enter`、`⇧Enter` 和 `⌘1`。用目标 `NSTextView` 的真实粘贴回调、富文本属性、剪贴板类型、面板可见性与隔离库只读核对断言。记录三次有效唤起，耗时中位数必须小于 75 ms。接着以九个不同样本逐个检查九个数字槽位，并尝试真实双击路径。
- `fallback` 观测未授权回写、HUD 与权限按钮。
- `desktop-driver journeys [CASE]` 运行真实卡片、预览、搜索、中文输入来源、跨进程拖拽、暂停、链接及设置用例（可选 `CASE` 过滤单项）。
- `desktop-driver pinboards [CASE]` 运行分组创建/改名/换色/拖拽重排、自定义标题、清理保护及多选批量操作用例（E2E-13 至 E2E-17、E2E-19）。
- `manual` 启动相同隔离实例并停留在交互 shell，可在图形桌面实操其余用例。交互 shell 需要 TTY。按功能地图的动作和证据要求操作，完成后在该 shell 输入 `exit`。不要在这次运行时启动另一个验证会话。

## 留证（Evidence）

每次运行打印独立的 `evidence=/tmp/verify-plio.…`。其中包含构建摘要、签名、Doctor、动作日志、隔离数据库的结果、空载内存、Plio 输出和清理记录。测试源日志只包含合成样本。截图或录屏只保存本次验证的应用窗口，记录动作、结果和对应 E2E ID。使用目标视图、真实剪贴板、副作用和只读数据库查询互相印证。

空载阈值按十进制 MB 判断，`proc_pid_rusage(RUSAGE_INFO_V0).ri_phys_footprint < 35,000,000` 字节。报告同时列原始 `ps -o rss=` KiB 及同机空白 AppKit 进程的两项基线。热键延迟从投递 HID 按下事件至 WindowServer 首次报告可见主面板，按键保持期间也持续采样。观测到面板后单独核对目标仍在前台。该值包含 WindowServer 采样误差。

## 清理（Cleanup）

Shell 的 EXIT、HUP、INT、TERM trap 负责清理。恢复运行前的键盘输入源。若产品将图片拖拽副本写入 macOS 默认临时目录，只清理本轮接收日志中与合成 PNG 字节一致的独立副本。只终止本轮登记的 Plio、测试目标与空白 AppKit PID。进程结束后逐项按原顺序恢复通用剪贴板的原始类型和字节，并重读比对。确认 `cleanup_failed=0`、`clipboard_restored=true`，检查 `cleanup.log` 中每个 PID 都已停止。私有剪贴板备份独立于证据，恢复成功后删除隔离数据、临时目录和备份。若恢复失败，按日志进入私有路径，在同一登录会话用该目录中的 `Desktop restore <该目录>/clipboard.plist` 重试。退出信号无法捕获时也可依此恢复，先确认本次应用已退出。保留证据目录。

## 辅助脚本（Helpers）

- [scripts/verify](scripts/verify) 是可执行入口，参数为 `doctor`、`capture`、`paste`、`fallback` 或 `manual`。
- [scripts/Desktop.swift](scripts/Desktop.swift) 是入口自动编译的 AppKit/Quartz 原生驱动源码。运行 `manual` 时可从交互 shell 调用 `"$PLIO_VERIFY_DESKTOP" windows "$PLIO_VERIFY_PID"` 查看窗口、`"$PLIO_VERIFY_DESKTOP" key 53` 发送 Esc，或用 `"$PLIO_VERIFY_DESKTOP" board-types` 观察类型。剪贴板备份由入口统一管理。
- [scripts/desktop-driver](scripts/desktop-driver) 构建并使用单独授权的图形驱动，调用见 Doctor。
- [scripts/journeys](scripts/journeys) 随 `desktop-driver journeys` 和 `desktop-driver paste` 调用，在入口已建好的隔离会话内运行。
- [scripts/pinboards](scripts/pinboards) 随 `desktop-driver pinboards` 调用，在入口已建好的隔离会话内运行分组与多选用例。
