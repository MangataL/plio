# 应用内正式版更新（E2E-23）

仅检查正式版更新，在菜单栏、设置侧栏与「设置 → 通用」中非打扰提示；用户点击后查看更新说明、流式下载校验并原地原子替换重启。

## 子功能（Sub-features）

- E2E-23 定时静默检查（开发版 `0.0.0` 默认跳过，设置 `PLIO_UPDATE_MANIFEST_URL` 或真实正式版本号时生效）、手动检查与更新弹窗展示。
- E2E-23 跳过指定版本（后台静默检查忽略、手动检查仍展示）与自动检查开关持久化。
- E2E-23 流式下载进度、取消下载、Ed25519 清单验签（配置公钥时强制）、SHA-256 完整性校验、解压验签与同卷原地原子替换重启。
- E2E-23 不可原地安装路径（非 `.app`、只读卷、`AppTranslocation` 或父目录不可写）平滑降级为打开下载页。

## 用户入口（How to get to it）

- 右键点击菜单栏图标：常驻「检查更新…」；发现新正式版时顶部出现「有新版本 vX.Y.Z 可用…」且菜单栏图标切为 `list.clipboard.fill`。
- 「设置 → 通用 → 软件更新」：控制「自动检查正式版更新」开关（`auto_check_updates`，默认开启），查看当前版本状态并点击「检查更新」或「查看更新…」。发现新版本时，设置侧栏底部版本号也会显示带蓝点的版本按钮。
- 更新弹窗：展示版本对比、更新包大小与中文更新日志，提供「跳过此版本」「查看发布页」「稍后」「下载并安装」（不可原地安装时变为「前往下载页」）。

## 使用 verify 驱动

前置条件：准备两个真实签名的临时打包版本（如 `PLIO_VERSION=1.0.0` 安装至可写临时目录 `Apps/Plio.app`，`PLIO_VERSION=1.1.0` 经 `scripts/build-macos-zip.sh` 打成 ZIP）与本地一次性 HTTP 服务器托管 `update-manifest.json`（及可选 `.sig`）和 ZIP。切勿改动日常 `/Applications/Plio.app`。

1. **自动检查与提示**：以 `PLIO_UPDATE_MANIFEST_URL=http://127.0.0.1:<port>/update-manifest.json` 与独立 `--data-dir` 启动 `Apps/Plio.app`（v1.0.0），确认约 15 秒后服务端收到 `/update-manifest.json` 请求，菜单栏右键顶部出现「有新版本 v1.1.0 可用…」，设置页显示发现新版本。
2. **跳过与设置持久化**：点击「跳过此版本」，核对只读库 `json_extract(settings,'$.skipped_update_version')` 为 `"1.1.0"` 且菜单栏提示消失；再次手动点「检查更新…」，确认仍弹出 v1.1.0 更新窗；在通用页切换「自动检查正式版更新」，核对 `json_extract(settings,'$.auto_check_updates')` 落库。
3. **下载、校验、原子替换与重启**：点「下载并安装」（或使用环境门控集成用例 `PLIO_E2E_UPDATE_MANIFEST_URL=... PLIO_E2E_TARGET_APP=... PLIO_E2E_DATA_DIR=... PLIO_E2E_OLD_PID=... swift test --package-path apps/macos --filter realEndToEndDownloadReplaceAndRelaunch`）。核对 ZIP 从服务端下载、SHA-256 与 `codesign --verify --strict` 通过、旧进程退出后 `Apps/Plio.app/Contents/Info.plist` 的 `PlioVersion` 变为 `1.1.0`、`.Plio-update-*` 临时目录被清理、新进程以原 `--data-dir` 启动且 `paste.sqlite3` 完好。
4. **不可原地安装降级**：在只读路径或非 `.app` 形态下打开更新窗，确认底部提示手动安装原因且主按钮显示「前往下载页」。

## 踩坑与注意事项（Gotchas）

- 仅接受正式版 `X.Y.Z`（不含 `-beta` / `-rc`）；预发布清单会被自动忽略。
- 当前 GitHub Release 使用临时签名且未经 Apple 公证，原地替换重启后如辅助功能权限失效属预期系统行为，需在系统设置重新勾选。
- Plio Stack 正在运行时点「下载并安装」会先弹出确认框提示将结束本次队列并重启。
