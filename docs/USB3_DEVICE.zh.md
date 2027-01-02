<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# Y700 四代通过长边 USB-C 直连 Mac

**实验功能，默认关闭。** 实验 #226 记录了旧版启动包在模式 2 下协商到 5 Gbit/s 的结果。当前版本已做主机回归，仍待真机复验。Mac 作为主机，平板运行 macOS 并提供 CDC-NCM 网卡及 CDC-ACM 调试端口。短边口维持 USB 2.0。

## 启用范围

当前 `dev` 使用上游 v1.1.0（`7e6ee045`）和[对应补丁集](../patches/v1.1.0-elden/series)。旧版 v1.0.0（`4c19514f`）使用[旧版补丁集](../patches/v1.0.0-elden/series)。旧版仅保留补丁回归。下文的打包命令要求 v1.1.0，不能混用两个版本的源码和输出。按 [README](../README.md) 的源码构建流程安装 `boards/elden` 并重新编译 `Sm8750Dwc3`（含 `Sm8750UsbNet.cpp`）和 `Sm8750UsbHost`。两个驱动共享新的交接请求，旧预构建包不能只改启动参数。

以下步骤仅供驱动开发者在台架上验证。先把 `ELDEN_REPO` 设为已应用整套补丁的上游源码绝对路径。使用安装向导准备的源码树，或保留上游 Git 历史及可反向校验的补丁。不要手工创建或修改 `.elden-wizard-stamp`。在 Linux 构建机的本仓库根目录用同一个 Bash 会话操作。每次实验新建独立目录，保留原有构建、发行包和默认配置。示例使用自动模式。若要复现实验 #226，请先确认使用长边口直连，再把示例中的 mode 设为 2。

```bash
set -euo pipefail
mkdir -p .build
run=$(mktemp -d "$PWD/.build/usb3.XXXXXXXX")
export ELDEN_OUT="$run/out"
export ELDEN_REL="$run/release"
export ELDEN_CONFIG="$run/usb3.toml"
export ELDEN_REPO="${ELDEN_REPO:?请先指定已打补丁的上游源码目录}"
mkdir -p "$ELDEN_OUT" "$ELDEN_REL"
python3 - <<'PY'
import os
from pathlib import Path
import tomllib
profile = "gpu_touch_wifi_usb_v017_dpuflip"
text = Path("config/elden_config.toml").read_text()
mode = 1
arg = f"elden-usb3-device={mode}"
text = text.replace('# "elden-usb3-device=1",', f'"{arg}",', 1)
args = tomllib.loads(text)["profiles"][profile]["extra_boot_args"]
assert [a for a in args if a.startswith("elden-usb3-device=")] == [arg]
Path(os.environ["ELDEN_CONFIG"]).write_text(text)
PY
```

### 生成独立的构建产物

参照[首次安装第 4 节的路线 B](FIRST_INSTALL.md#路线-b在-x86_64-linux-主机上从零编译-out-并打包-bootbin仅二次开发内核驱动时需要)准备 x86_64 Linux 环境和本地输入。沿用上面选择的上游提交和与其对应的 `series`。当前开发版使用 `7e6ee045`，跳过路线 B 中针对旧版 v1.0.0 的检出和补丁命令。确认 `boards/elden` 已复制到上游，并按第 2 节校验和放置本机固件。

将 `INPUTS` 和 `RECIPE` 设为 Apple 构建输入目录和私有账户配置文件的绝对路径，`DISK_SIZE_MIB` 取第 3 节为目标设备计算的值。以下命令在独立目录生成内核、固件、驱动和系统卷。源码打包脚本本身只负责重链接和打包。

```bash
: "${INPUTS:?请指定 Apple 构建输入目录}" "${RECIPE:?请指定账户配置}" "${DISK_SIZE_MIB:?请指定目标系统卷大小}"
[[ "$INPUTS" == /* && -d "$INPUTS" && "$RECIPE" == /* && -f "$RECIPE" ]]
export OUT="$ELDEN_OUT" ELDEN_INP="$INPUTS"
export ERHAI_BOARD=elden ELDEN_AUDIO_AW88461=1
export BOARD_DIR="$ELDEN_REPO/boards/elden"
unset ELDEN_ALLOW_HAZARD ELDEN_ROOT_IMAGE ELDEN_ROOT_UUID ELDEN_ENV_SCRIPT
python3 scripts/builder/elden_build.py --config "$ELDEN_CONFIG" --check-version --source-only >/dev/null
ELDEN_MODULES=$(python3 -c 'import tomllib; print(",".join(tomllib.load(open("boards/elden/modules.toml","rb"))["modules"]))')
export ELDEN_MODULES
(
    cd "$ELDEN_REPO"
    common=(--board-dir "$BOARD_DIR" --inputs "$INPUTS" --output "$OUT")
    ./tools/build kernel "${common[@]}"
    ./tools/build firmware "${common[@]}" --esp
    ./tools/build desktop "${common[@]}" --esp --persistent-data \
        --reset-after 0 --disk-size-mib "$DISK_SIZE_MIB" --recipe "$RECIPE"
)
```

### 打包和检查

子 Shell 结束后仍在本仓库根目录。确认以下命令使用刚构建的输出。全新生成的系统卷可能有不同的 UUID，仅当系统卷、信任缓存和现有安装匹配时才可进行下文的单文件 OTA。不能靠改写 UUID 强行匹配。

```bash
profile=gpu_touch_wifi_usb_v017_dpuflip
test -f "$ELDEN_OUT/builder/out/k27/kernel.macho"
test -s "$ELDEN_OUT/desktop/volumes/scratch-project.img"
ERHAI_BOARD=elden scripts/builder/elden-pack-boot.sh --profile "$profile" --config "$ELDEN_CONFIG"
BOOT_BIN="$ELDEN_REL/BOOT.BIN"
python3 scripts/verify_release.py --profile "$profile" --config "$ELDEN_CONFIG" \
    --boot-bin "$BOOT_BIN" --xml templates/qdl/flash_esp.xml
python3 scripts/builder/elden_build.py --config "$ELDEN_CONFIG" --profile "$profile" --check-boot "$BOOT_BIN"
sha256sum "$BOOT_BIN" "$BOOT_BIN.manifest.json" "$ELDEN_CONFIG" > "$run/verified.sha256"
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

   **下列操作会写入并重启平板。** 仅适用于系统卷 UUID、信任缓存、引导器及 `elden-ota` 版本都匹配的普通系统。任一项无法确认时停在离线检查。已启用 Gunyah 的机器必须使用配套的 EFI 和 BOOT.BIN 更新流程，禁止单独执行此命令。先设置并核对 `ELDEN_OTA_HOST` 为目标平板的 Wi-Fi SSH 别名，确认允许写入后再继续。

```bash
[[ "$BOOT_BIN" == "$run/release/BOOT.BIN" && "$ELDEN_CONFIG" == "$run/usb3.toml" ]]
sha256sum -c "$run/verified.sha256"
python3 scripts/builder/elden_build.py --config "$ELDEN_CONFIG" --profile "$profile" --check-boot "$BOOT_BIN"
ELDEN_CONFIG="$ELDEN_CONFIG" scripts/ota_push.sh --profile "$profile" \
    --host "${ELDEN_OTA_HOST:?请先核对平板 SSH 别名}" --boot-bin "$BOOT_BIN" --reboot
```

   等待桌面启动，核对平板启动参数（`sysctl -n kern.bootargs`）中的 `elden-usb3-device` 与本次模式一致。若参数缺失、发生回滚或引导守卫未通过，停止验收。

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
