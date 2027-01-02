# 10 分钟发布你的第一个 Elden 插件（新手实战与避坑指南）

这份教程专门写给想把皮肤、键盘布局、控制中心小组件或社区订阅源上架到平板 **EldenCenter「插件广场」**的作者。**全程无需给主仓库提 PR**，只要按下面步骤推到你自己的公开 GitHub 仓库，定时聚合任务会自动收录并通过多路镜像同步到所有用户的平板广场。

> 如果你需要查询完整的 21 个插槽、Broker v2 JSON-RPC 协议与 15 项能力定义，请看 [插件开发协议参考（plugin-development.md）](plugin-development.md)。

---

## 一、先选发布形态（3 种方式任选）

| 你想发什么 | 仓库打什么 GitHub Topic | 插件 `id` 规则（必须全小写） | Release 附件要求 |
| --- | --- | --- | --- |
| **单个插件 / 皮肤 / 布局**（最简单） | `elden-plugin` | `io.github.<用户名>.<仓库名>` | `plugin.eldenpack` + `elden-plugin.json` |
| **单仓库多插件合集**（一次发多套皮肤/布局） | `elden-plugin` | `io.github.<用户名>.<仓库名>.<子包名>` | `<子包名>.eldenpack`（多个）+ 汇总的 `elden-plugin.json` |
| **维护社区第三方订阅源**（整理收录别人的插件） | `elden-plugin-feed` | 源内条目保留原插件 ID | 仓库默认分支根目录放 `plugins-v2.json`（或 `registry/plugins-v2.json`） |

---

## 二、10 分钟发布单个插件（手把手流程）

下面以 GitHub 账号 `Alice`、仓库名 `FrostKeys` 为例（注意：**用户名和仓库名带大写字母时，`id` 必须全部转成小写** `io.github.alice.frostkeys`）。

### 第 1 步：准备插件目录

从主仓库生成现成模板（自带打包脚本 `pack_eldenpack.py` 和自动发版工作流）：

```bash
python3 scripts/create_plugin_repo.py Alice/FrostKeys ./FrostKeys
cd FrostKeys
```

目录结构如下：

```text
FrostKeys/
├── .github/workflows/release.yml   # 推送 v* 标签时自动打包并发布 Release
├── pack_eldenpack.py               # 校验并打包工具
├── README.md
└── plugin/
    ├── manifest.json               # 插件清单（名称、ID、版本、插槽）
    └── theme.json                  # 外观/布局内容（按插槽不同文件名可自定义）
```

### 第 2 步：改 `manifest.json` 和内容文件

打开 `plugin/manifest.json`，确认最关键的 5 个字段：

```json
{
  "api_version": 2,
  "id": "io.github.alice.frostkeys",
  "name": "冰霜玻璃键盘",
  "version": "1.0.0",
  "author": "Alice",
  "description": "半透明磨砂键帽配细边框，适合深浅色模式。",
  "kind": "theme_pack",
  "slot": "keyboard.theme",
  "payload": "theme.json",
  "entrypoint": null,
  "capabilities": [],
  "min_host_version": "3.1.0"
}
```

- **纯声明式皮肤/布局**（`theme_pack` / `layout_pack`）：`entrypoint` 必须是 `null`，`capabilities` 必须是 `[]`，且 `payload` 文件如果写了 `"id"` 字段，必须与 `manifest.json` 里的 `"id"` 完全一致。
- **可执行插件**（`widget` / `slot_provider` / `extension`）：`entrypoint` 指向包内相对路径（如 `"plugin.py"` 或编译好的 arm64 二进制），并只申请实际用到的 `capabilities`。

### 第 3 步：本地自检 + 拖进平板实测

先跑一次不产文件的快速体检，确保 ID、Schema、版本、路径安全全过：

```bash
python3 pack_eldenpack.py plugin --github Alice/FrostKeys --tag v1.0.0 --check-only
```

看到 `OK (check-only)` 后，打一个本地测试包：

```bash
python3 pack_eldenpack.py plugin --out ./frostkeys-test.eldenpack
```

把 `frostkeys-test.eldenpack` 传到平板，**双击**或直接**拖进 EldenCenter「插件与外观」窗口**：
- 外观/布局包：切到「外观与插槽」选中试用；
- 可执行插件：切到「已安装与权限」点「信任并启用」验证功能。

### 第 4 步：推到 GitHub 公开仓库并加 Topic（最容易漏的一步！）

1. 在 GitHub 网页新建一个 **Public（公开）** 仓库 `Alice/FrostKeys`，把本地文件推上去：
   ```bash
   git init -b main
   git add .
   git commit -m "init: 冰霜玻璃键盘 v1.0.0"
   git remote add origin https://github.com/Alice/FrostKeys.git
   git push -u origin main
   ```
2. **添加 Topic（决定能否被广场自动发现）**：
   - 打开仓库首页，点右上角 **About** 旁边的齿轮图标 ⚙️；
   - 在 **Topics** 输入框里填入 **`elden-plugin`** 并回车，点 **Save changes**。
3. **确认 Actions 写权限**：
   - 打开仓库 **Settings → Actions → General → Workflow permissions**，确认允许工作流读写内容（模板的 `release.yml` 已声明 `permissions: contents: write`，一般默认即可用；若组织仓库禁止写权限需手动放行）。

### 第 5 步：打 `v1.0.0` 标签触发自动发版

```bash
git tag v1.0.0
git push origin v1.0.0
```

切到仓库的 **Actions** 页签等待约 30 秒，绿色通过后打开右侧 **Releases** 页面确认：
1. 该版本是 **Latest（正式版）**，不是 Draft 或 Pre-release；
2. 附件区里**同时存在** `plugin.eldenpack` 和 `elden-plugin.json` 两个文件。

### 第 6 步：验证上架成功

- 主仓库定时聚合工作流每 **30 分钟** 自动扫描一次 `topic:elden-plugin` 并刷新 `plugin-index` 分支上的 `community-v2.json`；
- 之后打开平板 **EldenCenter → 插件与外观 → 插件广场 → 同步广场**，用「来源：社区发现」或搜索插件名/简介即可一键安装。
- 以后更新版本时：同时递增 `manifest.json` 里的 `version`（例如改为 `1.0.1`）并推送新标签 `v1.0.1`，**不要覆盖旧标签**。

---

## 三、进阶：一个仓库发多套皮肤/布局（合集仓库）

不想每做一套皮肤就建一个仓库？新版打包器与自动发现已支持**单仓库多插件**：

1. 把每个子插件放独立目录（例如 `packs/neon/`、`packs/ink/`），每个子目录的 `manifest.json` 保持 ID 前缀绑定到当前仓库：
   - `packs/neon/manifest.json` → `"id": "io.github.alice.themes.neon"`
   - `packs/ink/manifest.json` → `"id": "io.github.alice.themes.ink"`
2. 本地体检与打包命令（一次传入多个目录）：
   ```bash
   python3 pack_eldenpack.py packs/neon packs/ink --github Alice/Themes --tag v1.0.0 --check-only
   python3 pack_eldenpack.py packs/neon packs/ink --github Alice/Themes --tag v1.0.0
   ```
   会在 `dist/` 下生成 `neon.eldenpack`、`ink.eldenpack` 和一份汇总好的 `dist/elden-plugin.json`（`schema_version: 2`）。
3. 把 `.github/workflows/release.yml` 里的打包行改成传入所有子目录（例如 `python3 pack_eldenpack.py packs/* --github "$GITHUB_REPOSITORY" --tag "$GITHUB_REF_NAME"`），上传附件保持 `dist/*.eldenpack dist/elden-plugin.json` 即可。

---

## 四、进阶：发布“社区第三方订阅源”（`elden-plugin-feed`）

如果你想整理一份主题精选源或团队内部插件源，供大家在广场里一键发现并订阅：

1. 建一个公开 GitHub 仓库，在 **About → Topics** 添加 **`elden-plugin-feed`**；
2. 在默认分支根目录放一份 `plugins-v2.json`（或 `registry/plugins-v2.json`），结构与主仓库 [registry/plugins-v2.json](../registry/plugins-v2.json) 相同：
   ```json
   {
     "schema_version": 2,
     "feed_name": "我的 Y700 主题精选源",
     "updated_at": "2027-01-02",
     "items": [
       {
         "id": "io.github.alice.themes.neon",
         "name": "霓虹玻璃皮肤",
         "version": "1.0.0",
         "author": "Alice",
         "description": "高对比霓虹磨砂键帽",
         "kind": "theme_pack",
         "slot": "keyboard.theme",
         "download_url": "https://github.com/Alice/Themes/releases/download/v1.0.0/neon.eldenpack",
         "mirror_urls": [],
         "sha256": "<64位小写hex>",
         "capabilities": [],
         "min_host_version": "3.1.0"
       }
     ]
   }
   ```
3. 聚合任务校验通过（至少包含 1 个合法且带 64 位 `sha256`、HTTPS 下载链接的条目）后，用户会在平板「插件广场 → 发现的社区第三方订阅源」里看到你的源并可**一键订阅**（不会在未经用户确认前强行混入默认列表）。

---

## 五、为什么广场搜不到我的插件？10 大常见避坑排查清单

自动发现为了防冒充和防恶意链接，校验非常严格；**下面任意一条没满足都会被静默过滤**，请逐项核对：

| # | 常见踩坑 | 现象 / 原因 | 正确做法 |
| :---: | --- | --- | --- |
| 1 | **`id` 带了大写字母** | GitHub 用户名是 `Alice`，`manifest.json` 写成了 `io.github.Alice.Frost` | **`id` 必须全部小写**：`io.github.alice.frost` |
| 2 | **仓库忘了加 Topic** | 搜不到仓库 | 到仓库首页 **About ⚙️ → Topics** 加 `elden-plugin`（订阅源加 `elden-plugin-feed`） |
| 3 | **仓库是 Private 或 Archived** | GitHub Search API 只搜公开活跃库 | 确保仓库为 **Public** 且未归档 |
| 4 | **Tag 漏写 `v` 或与 `version` 不一致** | 单插件库打了 `1.0.0` 而不是 `v1.0.0`，或 `manifest.version` 还是 `0.1.0` | 单插件库必须严格满足 `tag == v<manifest.version>`（如 `v1.0.0` 对应 `"1.0.0"`） |
| 5 | **发成了 Pre-release 或 Draft** | `releases/latest/download/elden-plugin.json` 返回 404 | 勾选 **Set as the latest release** 发布为正式版 |
| 6 | **Release 缺少 `elden-plugin.json` 或改了包名** | 聚合器找不到元数据或 URL 校验失败 | 必须上传 `elden-plugin.json`；单插件包名固定为 `plugin.eldenpack` |
| 7 | **`download_url` 指向外部站或填了 `mirror_urls`** | 社区自动发现禁止外链与自定义镜像（客户端会自动走可信镜像回退） | 保持 `pack_eldenpack.py --github` 自动生成的同仓库 Release 地址，且 `mirror_urls: []` |
| 8 | **Swift/原生二进制插件用 `ubuntu-latest` 打包** | 模板默认在 Linux Runner 上打包，编不出 macOS `arm64` 二进制 | 含 Swift/C 原生代码的插件，把 `release.yml` 的 `runs-on` 改成 `macos-15` 并先编译再打包 |
| 9 | **Actions 报 `403 Resource not accessible`** | 仓库限制了 `GITHUB_TOKEN` 写权限 | 检查 Settings → Actions → General → Workflow permissions |
| 10 | **刚推完立刻刷新没看到** | 定时聚合每 30 分钟跑一次，客户端也有 30 分钟本地缓存 | 等待下一轮同步，或在平板点击广场右上角 **「同步广场」** 强制刷新 |

### 一条命令验证你的 Release 是否已可被广场抓取

发布完 Release 后，在自己电脑终端跑一下（替换成你的 `OWNER/REPO`）：

```bash
curl -fsSL https://github.com/OWNER/REPO/releases/latest/download/elden-plugin.json
```

如果能直接打印出包含 `id`、`sha256`、`download_url` 的合法 JSON，且 `download_url` 指向同仓库 `releases/download/v.../*.eldenpack`，就说明 Release 产物完全合规，等待自动收录即可。
