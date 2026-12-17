# 空载资源、退出与硬件体验

冷启动后记录 Plio 和同机空白 AppKit 的占用，清理后复核本轮进程与真实剪贴板。

## 子功能（Sub-features）

- E2E-12 空载物理占用小于 35 MB，同时报告 RSS 及空白 AppKit 对照。
- E2E-12 退出后本轮 PID 全部消失，剪贴板及证据已恢复或留存。
- E2E-12 全屏 Space、液态玻璃、多显示器、触控板和提示音体感确认。

## 用户入口（How to get to it）

从签名的 macOS app 冷启动，用菜单栏右键「退出 Plio」或面板「更多操作 → 退出 Plio」结束用户会话。绝对资源指标通过验证脚本观测。

## 使用 verify 驱动

前置条件：桌面未锁定、没有其他 Plio 实例。硬件项需要对应屏幕与触控板。

- E2E-12 运行 `.agents/skills/verify-plio/scripts/verify capture`，核对冷启动后、首次按热键前测到的 `memory.tsv`。读取实际字节，检查 Plio `phys_footprint` 小于 35,000,000，并列出空白 AppKit 的同口径数值与双方 RSS。此时 Plio 已预建面板，测量包含其空载成本。
- E2E-12 运行退出后核对 `cleanup.log` 中本轮各 PID 已停止，剪贴板项、类型和字节重读相等，证据目录仍存在。需要菜单退出路径时在 `verify manual` 内从菜单点击退出，检查 Plio PID 消失后再退出验证 shell。
- E2E-12 请使用者在全屏 App 上方按 `⇧⌘V`，确认未切 Space 及 Liquid Glass 折射。连接多个显示器，从每个屏幕定位鼠标并确认面板出现位置。使用支持的触控板判断 120 Hz 横滚；验收提示音听感前需先在「设置 → 通用」打开「提示音」（新库默认关闭）。

## 踩坑与注意事项（Gotchas）

RSS 和物理占用含义不同。报告两者原始单位和换算结果，资源阈值只比较物理占用字节数。软件采样无法代表触控板体感。注意 macOS `FileManager.default.temporaryDirectory` 忽略 `TMPDIR`，图片拖出（`com.paste.app.drag-exports`，7 天 TTL）与文件回退导出（`com.paste.app.file-exports`，24 小时 TTL）写入系统默认临时目录；`verify` 仅自动清理 `target-B.jsonl` 中匹配合成 PNG 字节的拖出副本，其余临时导出由后台维护任务按 TTL 回收。
