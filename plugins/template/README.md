# Elden 插件仓库模板

用主仓库的 `python3 scripts/create_plugin_repo.py OWNER/REPO 输出目录` 生成此项目（已自动填入全小写插件 ID 与打包脚本）。完整图文级教程与 10 大避坑清单请看主仓库的 `docs/PLUGIN_PUBLISH_GUIDE.md`。

1. 修改 `plugin/manifest.json` 和 `plugin/theme.json`（两处 `id` 必须完全一致且全小写 `io.github.<owner>.<repo>`；多插件合集使用 `io.github.<owner>.<repo>.<slug>`）。
2. 本地预检与试装：
   ```bash
   python3 pack_eldenpack.py plugin --github OWNER/REPO --tag v1.0.0 --check-only
   python3 pack_eldenpack.py plugin --out demo.eldenpack
   ```
   将 `demo.eldenpack` 拖进平板 EldenCenter「插件与外观」窗口即可实测。
3. 推送到公开 GitHub 仓库，在首页 **About ⚙️ → Topics** 中添加 **`elden-plugin`**。
4. 确认 `manifest.json` 的 `version` 为 `1.0.0` 后推送标签 `v1.0.0`，Actions 会自动发布正式版 Release（含 `elden-plugin.json` 与 `*.eldenpack`）。后续更新请同时递增版本号和新标签。
5. 等待定时聚合（每 30 分钟）或在平板点「插件广场 → 同步广场」即可搜到并一键安装。
