# Plio 功能验证地图

## 基线前置条件

从仓库根目录运行 [verify-plio](../SKILL.md)。每轮使用签名的 `dist/Plio.app`、独立空历史、独立临时目录和合成样本。桌面保持解锁。需要真实自动粘贴时应同时验证驱动投递权限和 Plio 的辅助功能授权。

## 驱动约定

默认使用 `.agents/skills/verify-plio/scripts/verify manual` 内准备的 CopySource 和 PasteTarget。手动键鼠操作只针对本次测试窗口。通过功能名、菜单项、可访问性标签或当前窗口坐标定位。截图前关闭个人窗口覆盖，使用应用专属的窗口截图。交互 shell 中可以运行 `sqlite3 -readonly -json "$PLIO_VERIFY_DB" 'SELECT id,kind,preview_text,source_app_name,updated_at,deleted_at FROM items ORDER BY updated_at DESC,id DESC'` 生成证据。

## 留证与跳过上报规范

记录每个 ID 的前置条件、动作和结果。行为通过截图、窗口或输入日志以及隔离库或其他真实副作用共同证明。失败保留系统状态、命令、复现和证据路径。环境不满足时明确标为阻塞，记录实际观察到的权限或系统状态。物理硬件体感另由使用者确认。

## 功能条目契约

各条目按子功能、用户入口、驱动配方和注意事项组织。标有多个入口或分支时逐个留证。

## 功能索引

- [捕获、来源与卡片](capture.md) E2E-01/02/04
- [面板缩放、搜索、快捷粘贴与真实拖拽](paste.md) E2E-03/04/06/07/21
- [链接和网络开关](links.md) E2E-05
- [暂停、辅助功能与设置](settings.md) E2E-08/09/11
- [资源、清理与硬件体验](resources.md) E2E-12
- [分组、手工排序、标题、清理与多选](pinboards.md) E2E-13 至 E2E-17、E2E-19
- [搜索图片中的文字](image-text.md) E2E-18
- [Plio Stack 逐条粘贴](paste-stack.md) E2E-20
- [编辑卡片内容](edit-content.md) E2E-22
- [应用内正式版更新](updates.md) E2E-23
