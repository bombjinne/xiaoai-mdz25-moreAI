# 小爱音箱 MDZ-25-DA 改造（moreAI）

给小米小爱音箱 **MDZ-25-DA / S12A**（Amlogic A113X）接入大模型和 Web 配置面板，同时**保留原生语音能力**——家电控制、音量、闹钟、天气仍然走小米云端。

---

## ⚠️ 使用前必读

> **1. 本项目全程由大模型（AI）生成与修改，没有经过人工逐行检查。**
> 代码、命令、文档都存在出错、过时或危险操作的可能。**请仔细阅读后自行判断**，不要直接照抄执行。遇到与本文不符的现象，以设备实际输出为准。
>
> **2. 改造有一定概率把设备刷成砖。**
> 涉及写 SPI NAND 分区、刷 rootfs、替换系统服务。会导致**保修失效**、原厂 OTA 失效。刷坏后只能用 CH340 串口救砖，且不保证一定能救回。
>
> **3. 仅供个人使用与技术参考。**
> 请只在你**自己拥有**的设备上操作。**因使用本项目造成的任何设备损坏、数据丢失、账号异常或其他损失，本人概不负责。**

如果这三点你不能接受，请不要继续。

---

## 能做什么

| 能力 | 说明 |
|---|---|
| 大模型问答 | 小爱答不上来的问题转给大模型（任意 OpenAI 兼容接口），用音箱自己的声音播报 |
| 原生能力保留 | 开灯 / 调音量 / 放歌 / 闹钟 / 天气 仍由小米云端处理，不走大模型 |
| Web 配置面板 | 局域网打开 `http://音箱IP:8080/`，改 Key、切 TTS、备份分区、看设备资源 |
| 语音打断 | 大模型播报中喊"小爱同学，闭嘴"立即停止 |
| 开机自恢复 | 逻辑全放在可写的 `/data`，rootfs 只固化一行钩子，重启自动挂载 |

### 做不到

- 改唤醒词（"小爱同学"是固件 + 云端固定，本项目只接管唤醒后的流程）
- 不等唤醒就打断播报（需本地 KWS + 独立录音通道，本机未验证）
- 大模型答完后 8 秒内直接追问（设备缺 `vad_record.sh` / `capture_pcm`）
- 用 system1 做 A/B 双系统（本机 system1 有持久坏块，squashfs 挂不上）

---

## 仓库结构

```
.
├─ 小爱音响MDZ-25-DA改造可行性与步骤.html   ← 完整操作手册（建议先读这个）
├─ 03_音箱端文件/          要拷到音箱 /data 与 /data/www 的全部文件
│  ├─ 部署.sh              一键上传 + 权限 + 语法自检
│  ├─ data/                init.sh / interrupt_guard.sh / ettsc …
│  ├─ www/                 Web 面板（静态 + shell CGI，无外部依赖）
│  └─ 大模型客户端/         native_first_client.sh + env 模板
├─ 02_EdgeTTS编译/         端侧 EdgeTTS（ettsc）Rust 源码与编译脚本
├─ system_patch/           rootfs 补丁（sshen 钩子、webui 启动、静态 busybox）
├─ tools/                  串口进 U-Boot、传镜像、恢复 SSH 的电脑侧工具
└─ 一键恢复SSH.bat         A 方案入口（临时拿到 shell，不写 NAND）
```

`backup/`（固件镜像）不进仓库：体积大，且可能包含设备密钥信息。

`system_patch/usr/bin/busybox-web` 是第三方静态 busybox（Debian 1.37 编译，自带 httpd + CGI，遵循 GPL 2.0），`ettsc` 二进制由 `02_EdgeTTS编译/ettsc源码` 交叉编译而来，两者都直接放在仓库里方便开箱使用。

---

## 快速开始

**前置条件**：CH340 串口线 + 3P 转接线、Python 3、一台 Linux（重打包 rootfs 必须用 Linux，Windows 会丢权限位和软链）。

```bash
# 1. 拆机接串口（断电操作，只接 TX/RX/GND，不接 VCC）
#    接好后音箱一直通电，串口 115200 8N1

# 2. 先拿到临时 shell 验证链路（不写 NAND，断电即复原）
notepad tools\wifi.conf          # 填你自己的 SSID / 密码 / 静态 IP
python tools\restore_ssh.py      # 按提示断电 3 秒再上电

# 3. 确认能 ssh 进去之后，再去读手册刷 rootfs 固化开机钩子
ssh -i ~/.ssh/你的密钥 -o HostKeyAlgorithms=+ssh-rsa root@音箱IP
```

**第 2 步只是验证工具链**，跑的是 initramfs，小爱本体没起来。要日常使用必须按手册第 6 节刷 rootfs——那一步才会写分区，也才是真正有变砖风险的地方。

---

## 第一次配置

1. 浏览器打开 `http://音箱IP:8080/`
2. **大模型接入**：填 Base / Key / Model，点"测试连接"确认通
3. **语音播报**：选 TTS 档位（原生 / 端侧 ettsc / 服务端），**改完必须点保存**
4. 语音测试四句：家电指令 → 天气 → 开放问答 → 点名词

详细步骤、参数含义、踩坑记录都在 **[小爱音响MDZ-25-DA改造可行性与步骤.html](小爱音响MDZ-25-DA改造可行性与步骤.html)**。

---

## 几个必须知道的坑

这些是实测踩出来的，写在这里是因为它们最容易让人以为"项目坏了"：

1. **音量有两套体系，相乘关系**。`amixer Master` 是硬件 DAC 增益（固定 182），`ubus player_set_volume` 才是软件音量。动 Master 会把硬件压死，此时 App 调到 100% 也没声音。**永远只走 ubus。**
2. **env 文件不能是 CRLF**。尾部 `\r` 会让 URL 变成 `.../v1\r/chat/completions`，curl 直接报 `Illegal characters found in URL`。上传前 `tr -cd '\r' < env | wc -c` 必须为 0。
3. **画面没变先怀疑缓存**。改 `app.js` / `style.css` 后要在 `index.html` 引用上加 `?v=日期`。
4. **`/tmp/native_first_busy` 残留会让音箱装聋**。客户端被 kill 时不会清理，表现为所有唤醒被静默丢弃。现在有 120 秒超时保护，紧急时 `rm -f`。
5. **别用 `dd` 写 `/dev/mtdblockN`**。它不擦除也不跳坏块，第一个坏块就断。必须 `flash_erase` + `nandwrite`。
6. **MTD 设备号是 `90:(2N)`**，不是 `90:N`。写错过一次，把 boot0 当 mtd4 擦了。

---

## 参考项目

本项目的思路和部分实现来自以下开源项目，感谢作者：

- **[open-speaker-llm/xiaomi_ai_llm](https://github.com/open-speaker-llm/xiaomi_ai_llm)** — 基础框架：客户端分流逻辑、`sshen` 钩子、env 配置体系、分区与引导文档
- **[coderzc/open-xiaoai-bridge](https://github.com/coderzc/open-xiaoai-bridge)**、**[vv314/xiaoai-tts](https://github.com/vv314/xiaoai-tts)**、`miai` crate — `mediaplayer` 控制与 `mibrain ai_service` 调用格式
- **[dev.peterroe.me/embedded/xiaoai](https://dev.peterroe.me/embedded/xiaoai)** — 原生 TTS 的 save/play/volume 参数
- **[微软 EdgeTTS](https://github.com/rany2/edge-tts)** — 端侧 `ettsc` 的协议实现与音色；`vendor/edge-tts` 遵循其 GPL-3.0 许可
- **[Agnes AI](https://platform.agnes-ai.com/)** — OpenAI 兼容的免费额度文本模型

被评估后排除的项目（xiaoai-doubao 等）及原因见手册第 14 节。

---

## 许可与责任

仓库内代码可自由参考、修改、分发，请保留出处。

**再次强调**：本项目由 AI 生成，无人工审查；改机有变砖风险；作者不对使用后果承担任何责任。请自行判断、自行备份、自担风险。
