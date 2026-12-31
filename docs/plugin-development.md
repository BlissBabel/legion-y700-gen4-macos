# Elden 插件与自定义布局开发指南

本文档面向希望为 Lenovo Legion Y700 Gen 4 (macOS) 状态中心编写社区插件、扩展卡片、视觉浮层或自定义弹窗布局的开发者。

## 1. 架构概览：单权限微内核 + 进程外沙箱插件

为了解决“每个小工具都要单独开系统权限”的痛点，同时避免第三方代码破坏休眠握手（`OFFCONSOLE`）或触发触控死锁，Elden 用户态采用四层隔离拓扑：

| 层级 | 组件 | 权限归属 | 隔离边界 |
|---|---|---|---|
| 常驻微内核宿主 | `EldenStatus.app` | **唯一**「系统与App保护覆盖」授权，本机证书固签升级不掉权 | 核心极简，不加载任何第三方动态库（禁用第三方 `dlopen`） |
| 同包原生 Worker | `Contents/Helpers/elden-pad-worker`<br>`Contents/Helpers/elden-kbd-worker` | 密封签名 + `Process()` 直拉，自动继承宿主单次授权 | 独立操作系统进程，崩溃由内核自动释放触控独占锁，父进程退出自动销毁 |
| 进程外社区插件 | `~/Library/Application Support/Elden/Plugins/<name>/` | **零独立 TCC 权限**，仅通过受控 Broker 申请声明的能力 | 独立子进程；超时 1.5s 自动降级；60s 内异常退出 3 次自动熔断停用 |
| 按需管理面板 | `EldenToolbox.app` | 零 TCC 权限 | 首次授权引导、插件信任审批与启停、诊断排障，随开随关 |

## 2. 插件目录与 `manifest.json` 规范

插件目录查找优先级（**高优先级命名空间不可被低优先级静默覆盖**）：

1. 官方内置：`EldenStatus.app/Contents/Resources/BuiltinPlugins/`（保留 `org.elden.builtin.*` 前缀，社区插件禁止冒充）
2. 管理员级：`/Library/Application Support/Elden/Plugins/`
3. 用户级：`~/Library/Application Support/Elden/Plugins/`

每个插件是一个独立文件夹，至少包含 `manifest.json` 与可执行入口文件（入口路径严禁包含 `../` 目录穿越或绝对路径）：

```json
{
  "id": "com.example.my-plugin",
  "name": "我的示例插件",
  "version": "1.0.0",
  "author": "YourName",
  "description": "一句话说明插件用途",
  "entrypoint": "my-plugin",
  "args": [],
  "capabilities": ["telemetry.read", "ui.statusbar", "ui.card"],
  "min_host_version": "2.4.0",
  "ui_placement": "home"
}
```

### 信任审批与安全边界
- 新放入的社区插件默认处于 **`pending`（待信任）** 状态，不会静默自启；用户需在 **Elden 工具箱 → 插件管理** 核对能力标签后点击 **「信任并启用」**（工具箱会自动移除 `com.apple.quarantine` 并补齐 `+x` 权限）。
- 如果社区插件后续修改了 `manifest.json` 声明的能力或替换了入口文件，其 SHA-256 摘要变化会自动撤销信任并回到 `pending`，杜绝静默提权。

### 能力清单（`capabilities`）

| 能力名 | 说明 | 安全边界 |
|---|---|---|
| `telemetry.read` | 只读获取宿主最新遥测（电量、功率、温度、刷新率、性能档位等） | 避免多插件重复轮询 IOKit 耗电 |
| `ui.statusbar` | 向顶部菜单栏追加自定义短标签 | 单行截断，最多 24 字符 |
| `ui.card` | 向控制中心主页（`home`）或扩展插件页（`plugins_page`）注册原生卡片 | 由宿主统一按原生 AppKit 渲染，零崩溃风险 |
| `ui.overlay` | 弹出屏幕顶部无焦点液态玻璃 HUD 浮层（500–5000ms） | 锁屏/离台时自动禁止显示 |
| `input.insert_text` | **高敏能力**：向当前焦点输入框插入纯 UTF-8 文本 | 工具箱橙色警告标识；**锁屏及密码框（`IsSecureEventInputEnabled()`）强制拦截**，禁止发送 Cmd/Ctrl 修饰键 |

## 3. Broker Unix Domain Socket 协议（NDJSON）

宿主启动已信任的插件子进程时，通过环境变量注入连接凭据：
- `ELDEN_BROKER_SOCK`：本地 Unix Domain Socket 路径（权限严格 `0600`，内核 `getpeereid` 校验必须为当前登录 UID）
- `ELDEN_PLUGIN_ID`：当前插件 ID
- `ELDEN_PLUGIN_TOKEN`：每次启动随机生成的 128-bit 认证令牌
- `ELDEN_PLUGIN_DIR`：插件目录路径
- `ELDEN_HOST_PID`：宿主 PID（建议插件监听父进程退出并自毁，避免孤儿进程）

通信格式为**按换行分隔的 JSON（NDJSON）**，每条消息占一行，必须先发 `hello` 完成认证：

```json
// 1. 插件 → 宿主：认证握手
{"id":"1","method":"hello","params":{"plugin_id":"com.example.my-plugin","token":"<ELDEN_PLUGIN_TOKEN>"}}
// 宿主 → 插件：
{"id":"1","ok":true,"result":{"host_version":"2.4.0","capabilities":["telemetry.read","ui.card"]}}

// 2. 插件 → 宿主：读取遥测（需 telemetry.read）
{"id":"2","method":"telemetry.get"}

// 3. 插件 → 宿主：设置状态栏短标签（需 ui.statusbar；传空字符串清除）
{"id":"3","method":"ui.statusbar.set","params":{"text":"CPU 42°C"}}

// 4. 插件 → 宿主：注册/更新控制中心原生卡片（需 ui.card；传空对象清除）
{"id":"4","method":"ui.card.set","params":{
  "title":"示例卡片",
  "symbol":"sparkles",
  "placement":"home",
  "items":[
    {"kind":"metric","symbol":"bolt.fill","title":"功耗","value":"4.5W","tone":"green"},
    {"kind":"toggle","id":"sw1","symbol":"switch.2","title":"自动模式","subtitle":"可选副标题","bool_value":true},
    {"kind":"segmented","id":"seg1","symbol":"slider.horizontal.3","title":"档位","options":["低","中","高"],"int_value":1},
    {"kind":"button","id":"btn1","symbol":"bell.badge","title":"执行动作","button_title":"运行"},
    {"kind":"note","title":"底部说明文字","tone":"secondary"}
  ]
}}

// 5. 插件 → 宿主：弹出无焦点 HUD 浮层（需 ui.overlay）
{"id":"5","method":"ui.overlay.show","params":{"title":"已切换","subtitle":"横屏 90°","symbol":"ipad.landscape","duration_ms":1500}}

// 6. 插件 → 宿主：向非密码框插入纯文本（需 input.insert_text）
{"id":"6","method":"input.insert_text","params":{"text":"你好世界"}}
```

### 宿主推送事件（Host → Plugin）
- `telemetry.update`：`{"event":"telemetry.update","params":{...}}`（仅推送给声明了 `telemetry.read` 的插件，按宿主刷新节拍广播）
- `ui.action`：`{"id":"<req_id>","event":"ui.action","params":{"action_id":"sw1","value":false}}`
  - 插件收到 `ui.action` 后须在 **1.5 秒内** 回传 `{"id":"<req_id>","ok":true}` 确认，否则宿主自动在卡片上显示超时降级提示而不阻塞主界面。

## 4. 社区自定义弹窗布局（`layout.json`）

除了插件卡片，用户与社区主题还可以通过 `~/Library/Application Support/Elden/layout.json` 自由定制 `EldenStatus` 主弹窗布局（也可在状态栏「外观与更新 → 弹窗布局」或工具箱「插件管理 → 自定义弹窗布局」一键打开）：

```json
{
  "density": "auto",
  "panel_width": 392,
  "nav_columns": 2,
  "home_sections": ["overview", "shortcuts", "controls", "plugins", "nav"],
  "hidden_controls": [],
  "card_corner_radius": 13,
  "card_opacity": 0.55
}
```

- `density`：`"auto"`（可用屏高 `< 860pt` 时自动紧凑无滚动条，大屏/竖屏自动舒展）、`"compact"`、`"comfortable"`
- `panel_width`：`360`–`520` pt（自动夹逼在安全范围）
- `nav_columns`：`2`（双列磁贴）或 `1`（单列列表）
- `home_sections`：自由排布或裁剪主页板块（可选值：`overview` / `shortcuts` / `controls` / `plugins` / `nav`）
- `hidden_controls`：按需隐藏主页硬件控件（如 `["torch"]`、`["pointer"]`）
- `card_corner_radius`：`6`–`20` pt；`card_opacity`：`0.25`–`0.85`
- 修改后发送通知 `org.elden.EldenStatus.reloadLayout` 或下次打开弹窗即可热生效。

## 5. 官方样板与 50 行快速上手

仓库 `plugins/examples/` 目录内置 4 个可直接编译安装的官方开源样板：

1. [`plugins/examples/swift-telemetry-card/`](../plugins/examples/swift-telemetry-card/) — 约 70 行 Swift 极简样板（遥测卡片 + 状态栏标签 + HUD 浮层）
2. [`plugins/examples/python-minimal-card/`](../plugins/examples/python-minimal-card/) — 约 50 行零依赖 Python 3 模板（平板上建议使用 `/opt/elden/python/bin/python3` 或编译为原生二进制）
3. [`plugins/examples/rotation-hud/`](../plugins/examples/rotation-hud/) — 屏幕旋转方向监听 + 无焦点方向提示 HUD 样板
4. [`plugins/examples/elden-voice-input/`](../plugins/examples/elden-voice-input/) — 复用 `tools/TinyASR` 离线语音识别 + `input.insert_text` 安全上屏样板

快速编译并安装任一 Swift 样板：

```bash
bash plugins/examples/swift-telemetry-card/build.sh --install
# 然后打开 Elden 工具箱 → 插件管理，点击「信任并启用」即可生效
```
