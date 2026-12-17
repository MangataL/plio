# 捕获、来源与卡片

复制内容后可从卡片查看历史及来源，重复内容提顶并显示最新来源。

## 子功能（Sub-features）

- E2E-01 五类内容的类型、时间及来源图标。卡片的来源应用名称与标识可在隔离历史中核对。
- E2E-02 两个前台 App 间复制相同内容，复用同一卡片、提顶并更新来源。
- E2E-04 Space 大预览、Delete 软删除和单击选中（已选单卡单击标题会进入行内重命名）。
- E2E-01/04 复制图片文件或多图时会逐项配对保存图片数据（`file_images`）；单个 `.gif` 文件在原剪贴板未变时优先保留原动图。

## 用户入口（How to get to it）

从 CopySource 或 PasteTarget 的 Edit → Copy 复制文本。在 Plio 中通过 `⇧⌘V` 或左键单击菜单栏 Plio 图标直接切换面板浏览历史（右键打开菜单，菜单中无「呼出面板」项）。

## 使用 verify 驱动

前置条件：空历史隔离实例与两个真实前台测试 App。

- E2E-01 运行 `.agents/skills/verify-plio/scripts/verify capture`，检查 `cards.json` 同时出现 text、image、files、link、color。运行 `desktop-driver journeys`，对照卡片的辅助功能树和隔离库中的来源标识。要核对每张卡的具体图标外观，需在允许窗口截图的会话中另行留图。
- E2E-02 同一运行先从 CopySource 复制 alpha、beta，再由 PasteTarget 复制 alpha。检查 `history.log` 中 alpha 一直只有一条、ID 相同且最后提顶，`source_app_name` 更新为 PasteTarget。
- E2E-04 用 `verify manual` 单击一张非首卡，截图记下选中变化。按 Space，截图记录大型预览，并用 Esc 返回。在历史页对未固定到任何分组的卡片按 Delete，查看隔离库的原记录仍存在且 `history_removed_at` 与 `deleted_at` 均非空，同时卡从面板消失（已固定卡片仅写 `history_removed_at`；全局搜索视图中按 Delete 不生效，需右键「彻底删除…」）。
- 图片文件与 GIF 补充：复制同时带文件 URL 和图片数据的临时图片文件后删除原文件，检查 `meta_json` 含 `file_images` 且空格预览显示「可粘贴已保存的图片」；复制单个 `.gif` 文件验证原剪贴板未变时保留动图，原件失效且仅剩静态预览时降级为 PNG 并弹提示。

## 踩坑与注意事项（Gotchas）

真实来源切换依赖前台 PID。复制后先等记录落库，再切前台应用。数据库结果只证明内容和来源存储，渲染验收需要应用窗口证据。
