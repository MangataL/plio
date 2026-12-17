# 搜索图片中的文字

## E2E-18 本机识别和图片搜索

使用 [verify-plio](../SKILL.md) 的隔离桌面、独立目录与合成素材。先确认没有其他 Plio 实例。样图可以使用 2560 × 1440 的 PNG，在白底上用清晰的黑字写入「审批记录」「预算」和「JUNIPER 7916」。记录原图的字节数和摘要。

## 用户入口

按 ⇧⌘V 呼出面板，选择「更多操作 → 设置… → 隐私 → 搜索图片中的文字」。回到接收应用后再呼出面板，按 ⌘F 输入图片中的关键词。

## 验证步骤

1. 用新库启动，保持开关默认关闭。复制样图的图片内容，核对图片卡片已经入库，记录该条目的 ID、尺寸和更新时间。
2. 打开开关，等待历史图片补扫（暂停记录期间会暂缓补扫，恢复记录后自动续扫）。核对同一条目的识别状态变为 `indexed`，时间保持不变。再复制一条不含上述关键词的普通文本作对照。
3. 分别搜索「审」「预算」和「JUNIPER」，并可在搜索「预算」时叠加「类型 → 图片 / 文本」或来源应用/分组筛选令牌验证组合筛选。每次核对搜索框实际内容、目标图片的尺寸和格式，并确认对照文本消失。保留可访问性树和隔离库查询结果。
4. 在英文命中时按回车。核对面板关闭、剪贴板包含 `public.png` 和 `com.paste.app.self-origin`，PNG 与样图字节一致。记录目标应用收到的图片附件。若显示「已复制，按 ⌘V 粘贴」，单独记录权限降级、快捷键和接收应用原生「粘贴」菜单的结果。菜单成功不能证明快捷键或自动粘贴成功。
5. 重复复制同图，核对仍只有一个条目，更新时间推进，索引保留。用带 `org.nspasteboard.ConcealedType` 的同图复核默认过滤时，更新时间应不变。
6. 关闭开关，核对图片文字索引为空，原图和尺寸信息保留。再次搜索「JUNIPER」应显示「没有找到匹配记录」。
7. 结束时核对本轮进程均退出、输入源恢复、剪贴板恢复比对成功，确认 `cleanup_failed=0`。

## 只读核对

在验证会话的隔离库中执行以下查询。记录识别状态和原图信息即可，无需导出识别文字。

```sh
sqlite3 -readonly "$PLIO_VERIFY_DB" "
  SELECT coalesce(json_extract(settings,'$.image_text_search'),0) FROM config;
  SELECT id,preview_text,updated_at,image_text_state FROM items
    WHERE kind='image' AND deleted_at IS NULL ORDER BY updated_at DESC;
  SELECT count(*) FROM image_text_fts;
"
```
