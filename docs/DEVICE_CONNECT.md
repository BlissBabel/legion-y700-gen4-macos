<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 一次性安装诊断与设备同步

## 使用范围

- [官网安装前评估](https://elden.0v0.live/get-started/plan)供下载前估算空间和核对条件。实际布局在电脑向导中读取、规划和确认。两端无需交换文件。
- 安装器连网后单独询问本次诊断。未勾选、跳过和取消均不上传，不影响安装。勾选并继续后，安装开始时读取现状，进度页可停止。尝试结束后后台发送一次，网络失败或关机不补发。仅发送阶段列表、结果和固定错误分类。禁止从异常字符串、账户、路径、代理、Wi-Fi 或日志截取自由文本。
- 首次进入桌面后打开工具箱「我的设备」，自愿选择参与统计（大区可不填）或连接账户。二者分别授权。只有核对发行清单、EldenEspDisk、Finder 和硬件摘要后才可上报。开启后在打开该页或点击同步时更新。工具箱可停止统计，与解绑及浏览器退出分开。
- 在[账户设置](https://elden.0v0.live/account/hardware)输入本机配对码，回到平板核对昵称与账户 ID 前缀，确认后才生效。转移需原设备凭证或由原账户先撤销授权。转移后原账户只保留原有历史，统计偏好需重新选择。

## 设备标识 v1

Linux 安装器从 soc0/serial_number 读取十进制无符号整数。Elden 内核使用同一 [Qualcomm socinfo 结构](https://github.com/torvalds/linux/blob/master/include/linux/soc/qcom/socinfo.h)，只从已校验的 SMEM item 137、format 0.10 起、偏移 96 处取 32 位 serial_num。soc_id 只检查型号。缺失、越界、零、全一均跳过。原值不得上传、写日志或写入安装收据。不会使用 ECID、平台 UUID 或固件常量代替。

摘要为 SHA-256(ASCII `elden.0v0.live/hardware/sm8750/v1/` 不带 NUL，后接 4 字节小端序列)。只读 sysctl `machdep.elden_hardware_v1` 提供 32 字节二进制摘要。工具箱只做小写十六进制编码并加前缀。合成输入 305419896 的字节为 78 56 34 12，预期值如下。

```text
sm8750-v1-24952f8f98f4a97b3b5f2a34859aaf4a0308d5b180b57f499181f5c486ca1544
```

32 位来源存在碰撞与枚举风险。摘要是假名标识，不能证明设备所有权、认证用户或作为安全凭据。实机验收请只比较同机两端是否相等以及不同平板是否不同，勿记录原值。未验证前不能宣称跨重装唯一。

## 接口与数据

客户端固定向 https://elden.0v0.live/api/v1/toolbox/ 发送 JSON POST，不带浏览器 Cookie，不跟随重定向。服务端不得记录正文或 Authorization，响应均禁用缓存。

| 路径 | 输入和作用 |
| --- | --- |
| diagnostics | 同意标志、事件与会话随机 ID、可用硬件摘要、TB322FC、模式、目标布局及 Android/Linux GiB、存储字节数、分区类别与起点和长度（512 字节扇区）、A/B 槽标志、可识别的 ZUXOS、阶段和结果。读不到填 null 或空数组。原始诊断最多保留 30 天。 |
| enroll | 平板生成 32 字节随机密钥，Base64URL 无填充，保存于本机钥匙串。用 Bearer 和 hardware 注册，权限独立于账户。后续请求使用同一设备凭证。 |
| start / stop | 开启或停止统计。关闭时先本地停止，网络失败可手动重试移除。 |
| pair / exchange / confirm | 获取 5 分钟配对码和私有 handle。网页批准后换得一次性 challenge 与待绑定账户提示。只有本机确认后提交 handle 和 challenge。有效期 90 天。 |
| sync | 发送硬件摘要、可选大区、授权选项、系统/组件版本、可用的容量与安装收据、事件 ID、桌面检查和毫秒时间。仅在同意统计时参与汇总。 |
| disconnect | 解除账户关联，统计授权不变。 |

安装器写入 Project 的 `opt/erhai/share/elden/install.json` 含随机安装会话 ID、模式、可读取的容量及已识别的目标版本。只在两次授权均允许时按会话对应诊断与桌面记录。安装器结束不代表已进入桌面。没有收据时不能推断重装次数。内核与驱动包修订取安装清单摘要，并不代表逐个运行中驱动的版本。

## 设备历史

设备同步可携带已加载的 org.erhai.driver 驱动名与版本。深度清理安装单独标记为 deep-clean-install。没有收据时不推断操作类型。

## Console 诊断扩展

仅本次勾选时发送。diagnostics 上限 16 KiB，其余请求仍为 8 KiB。installer 来自构建元数据，target 仅识别发布路径末尾的版本标签，缺失为 null。timeline 使用单调时钟相对毫秒，记录 stage、start、end、duration。code 仅拼接阶段与固定错误类别，摘要由站点生成，不传原始异常。initial 为 before 表示下载阶段前已完成首次读取，否则为 during。after 是操作结束时再次读取的分区和槽标志，失败可空，内核视图可能尚未刷新。每次最多 64 项，partial 表示截断或部分读取失败。旧报告只视作过程快照。

工具箱只在统计授权下附加收据中的 receiptVersion，与实际桌面 version 分开。会话和硬件不冲突才关联。收据首次同步时间不等于真实安装时间。每日无标识汇总可长期保留，不能反查账户。关闭分享不影响独立授权的安装诊断。
