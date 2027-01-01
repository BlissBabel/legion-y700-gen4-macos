<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# Y700 四代通过长边 USB-C 直连 Mac

**实验功能，默认关闭。** 实验 #226 记录了旧版启动包在模式 2 下协商到 5 Gbit/s 的结果。当前版本已做主机回归，仍待真机复验。 Mac 作为主机，平板运行 macOS 并提供 CDC-NCM 网卡及 CDC-ACM 调试端口。短边口维持 USB 2.0。

## 启用范围

当前 `dev` 使用上游 v1.1.0（`7e6ee045`）和[对应补丁集](../patches/v1.1.0-elden/series)。旧版 v1.0.0（`4c19514f`）使用[旧版补丁集](../patches/v1.0.0-elden/series)。选择与上游匹配的一整套补丁，按 [README](../README.md) 的源码构建流程安装 `boards/elden` 并重新编译 `Sm8750Dwc3`（含 `Sm8750UsbNet.cpp`）和 `Sm8750UsbHost`。两个驱动共享新的交接请求，旧预构建包不能只改启动参数。

以下步骤仅供驱动开发者在台架上验证。示例在构建机的仓库根目录生成自动模式（模式 1）的 TOML 副本，保留仓库内默认配置。若要复现实验 #226，请先确认使用长边口直连，再把示例中的 mode 设为 2。

```bash
mkdir -p .build
python3 - <<'PY'
from pathlib import Path
import tomllib
profile = "gpu_touch_wifi_usb_v017_dpuflip"
text = Path("config/elden_config.toml").read_text()
mode = 1
arg = f"elden-usb3-device={mode}"
text = text.replace('# "elden-usb3-device=1",', f'"{arg}",', 1)
args = tomllib.loads(text)["profiles"][profile]["extra_boot_args"]
assert [a for a in args if a.startswith("elden-usb3-device=")] == [arg]
Path(".build/usb3.toml").write_text(text)
PY
```

完成上述驱动编译后，沿用已有构建环境和系统镜像，在独立输出目录打包。使用同一配置验证实验镜像，`BOOT_BIN` 为新包的实际路径。

```bash
profile=gpu_touch_wifi_usb_v017_dpuflip
ERHAI_BOARD=elden scripts/builder/elden-pack-boot.sh --profile "$profile" --config "$PWD/.build/usb3.toml"
python3 scripts/verify_release.py --profile "$profile" --config "$PWD/.build/usb3.toml" --boot-bin "$BOOT_BIN" --xml templates/qdl/flash_esp.xml
```

| elden-usb3-device | 行为 |
| --- | --- |
| 省略或 0 | 保留原有 USB 2.0 路径 |
| 1 | 自动模式。仅在长边口确认 USB 数据主机、平板受电且固件上报 USB 3 方向时尝试 |
| 2 或 3 | 台架实验。固件未给出方向时分别指定正向或反向，有有效方向时仍采用固件值。仅限已确认的长边直连，禁止用于扩展坞 |

板上 GPIO 29 只切换 USB 2.0 数据线。自动模式下若固件未上报普通 USB 线的方向，连接会保持 480 Mbit/s。DP、xHCI 主机模式及休眠优先。速度切换会导致设备重新枚举，调试串口和网络连接可能中断。若 PHY 启动失败或尝试升级 5 秒后主机仍未配置设备，驱动尝试恢复 UTMI，避免同一次连接循环升级。

## 双口切换与休眠

沿用双口仲裁。短边口被选中时，即使 GPIO 29 仍在消抖、暂时为低电平，也禁止长边升级。切换到短边设备或主机模式之前先退出 SuperSpeed。唤醒后重新读取路由，只有控制器交还、长边设备路由确认且没有 DP 占用时才允许升级。

休眠或端口变化可以在释放控制器、开启 PHY、切换 PIPE 时取消升级。取消后先等 DWC3 确认返回 UTMI，再释放已开启的 PHY。同一次连接恢复时可以重试。真实的 PHY、PIPE 故障及配置超时仍需断开后再试。

在本仓库运行 `bash scripts/run_upstream_host_tests.sh`。其中 `usb_host_mux` 覆盖上述取消点、恢复延迟、双口路由与计时，`usb_gadget` 和 `usb_handoff` 检查描述符、端点与控制器交接。

## 实机验收与回退

1. 先按 [SECURITY.md](../SECURITY.md) 确认机型、备份、电量、分区保护和预刷检查，保留可恢复的原始启动包与独立的 Wi-Fi 管理通道。实验不需要改动 Android 启动分区。
2. 用已验证支持 5 Gbit/s 的线直连长边口。在 Mac 上运行 `system_profiler SPUSBHostDataType`，分别记录两种插头方向下 `erhai macOS debug` 的 Link Speed。平板日志须同时出现 `connected: super speed`。PHY ready 只说明物理层已启动。
3. 确认调试串口和 CDC-NCM 网卡均可用。通过 USB 网卡的链路本地地址双向传送测试文件，比对 SHA-256，并单独记录持续吞吐量。NCM 的 32 位速率通知采用 8b/10b 编码后的 4 Gbit/s 标称值，实际传输速度以测试为准。
4. 用 USB 2.0 线复测 480 Mbit/s，再检查拔插、睡眠唤醒、短边外设、长边 DP 和充电。出现断连或显示异常时停止试验，通过独立通道恢复原始启动包，或用未设置实验参数的原配置重新打包并执行完整门禁。
5. 仅在完成实测后写入脱敏的实验台账。模拟枚举和宿主机编译不能证明板端 5 Gbit/s 链路可用。

## 2026-12-30 实机记录（实验 #225）

TB322FC 运行 macOS 27.3，使用保留原引导器和虚拟机驱动的配套 OTA 包 `cc23ff46`。长边口未上报方向，本次用 `elden-usb3-device=2` 固定方向。重新插入时主机驱动记录 `side 0, PHY ready`，随后 DWC3 记录 `connected: high speed`。Mac 端也显示 480 Mb/s。引导守卫通过，虚拟机驱动为 `vm-enabled`。

| 条件 | Mac 协商速率 | Mac → Y700（MB/s） | Y700 → Mac（MB/s） |
| --- | --- | ---: | ---: |
| 原启动包，原线 | 480 Mb/s | 33.64 | 34.18 |
| 实验包，原线 | 480 Mb/s | 34.18 | 35.17 |
| 实验包，原线翻面 | 480 Mb/s | 36.54 | 38.21 |
| 实验包，第二根线 | 480 Mb/s | 36.20 | 37.63 |
| 实验包，第二根线翻面 | 480 Mb/s | 36.47 | 38.33 |

通过 CDC-NCM 接口的 IPv6 链路本地地址传输同一份 128 MiB 随机文件。每个方向测三次，表中为中位数。计时覆盖 TCP 数据传输，不含连接建立和传输后校验。每次接收均核对 SHA-256。当时未读取第二根线的电子标记，无法据此排除线材限制。后续对照见实验 #226。

## 2026-12-30 更换线材复测（实验 #226）

沿用实验 #225 的启动包、长边口和测速方法，未重新刷写或重启。Mac 端在测速前后均报告 5 Gb/s，平板端统一日志出现 `Sm8750Dwc3: connected: super speed`。这是 USB 3.0 设备模式，未测试雷电协议。

| 线材 | Mac 协商速率 | Mac → Y700（MB/s） | Y700 → Mac（MB/s） |
| --- | --- | ---: | ---: |
| 华为线 | 480 Mb/s | 33.51 | 34.45 |
| 用户提供的雷电线 | 5 Gb/s | 145.23 | 169.57 |

每项为三次传输的中位数，全部通过 SHA-256 校验。此次仅验证模式 2 下当前插头方向的连接与双向传输，自动方向识别、反向插入和睡眠唤醒仍待验证。
