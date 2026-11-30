# EdgeTTS 端侧二进制（ettsc）说明

## 结论先说：全网没有可直接下载的现成二进制

已彻底核查所有渠道（2026-11-22）：

| 渠道 | 结果 |
|---|---|
| 官方仓库 Releases | **空**，无任何二进制附件 |
| PR #1（首次加入设备端 TTS） | 正文声称含 `dist/ettsc`（0.95MB），但实际提交 `d8fb831` 里被 `.gitignore` 排除，**未进版本库** |
| PR #8（修复 MP3 解码漏洞） | 作者自己编译并部署成功（SHA-256 已知），但明确"产物未提交"，无下载链接 |
| fork / Gist / issues / 网盘 / 教程站 | 均无公开二进制 |
| 项目 README 与作者自述 | 明确写"端侧 TTS 要从源码构建，需 Rust、Zig、cargo-zigbuild" |

**所以这个目录提供完整源码 + 一键编译脚本，在目标电脑上编译一次即可。** 编译产物约 1MB，之后可反复使用。

## ettsc 是什么

音箱本机直连微软 EdgeTTS 的 Rust 小程序（`TTS_ENGINE=device` 档）：
- 音箱自己走 wss 连微软、做 Sec-MS-GEC v2 鉴权、拿 MP3，交原生 `miplayer` 播
- **不需要电脑/NAS 常驻**（ contrasted with `TTS_ENGINE=server` 的 FastAPI 方案）
- 纯阻塞 IO + rustls（内置根证书），产物为 **ELF 32-bit ARM 全静态 musl，无运行时依赖**
- 目标平台正是 MDZ-25-DA（A113X，32 位 armhf 用户态）

> 提示：你也可以不用它——直接走 Web 面板里「语音播报」的 **小爱原生** 档（零部署、就是小爱原声），或 **服务端 FastAPI** 档（电脑/NAS 上跑）。ettsc 只是"想在音箱本地换 EdgeTTS 音色且不想常驻电脑"时才需要。

## 编译步骤

### 1. 安装工具链（一次性）

见 `编译ettsc.sh` 脚本里按系统列出的命令（macOS / Linux / Windows 三套）。核心三件套：

- **Rust** stable + target `arm-unknown-linux-musleabihf`
- **Zig**（作为交叉链接器）
- **cargo-zigbuild**

Windows 用 winget：
```powershell
winget install Rustlang.Rustup
winget install zig.zig
# 重启终端后
rustup default stable
rustup target add arm-unknown-linux-musleabihf
cargo install cargo-zigbuild
```

### 2. 编译

在本目录（`02_EdgeTTS编译/`）执行：

```sh
sh 编译ettsc.sh all      # 检查工具链 → 编译 → 校验
# 或工具链已装好：
sh 编译ettsc.sh build
# 只校验已有产物：
sh 编译ettsc.sh check
```

产物：`ettsc源码/dist/ettsc`

### 3. 校验（应看到）

```
32-bit ARM, EABI5, statically linked
大小约 1,021,112 字节（修复版）
```

源码及 vendor 依赖（`minimp3` 已本地打补丁修复 RUSTSEC-2025-0044）都在这个目录，`Cargo.lock` 已锁定版本，编译可复现。

## 部署到音箱

```sh
scp ettsc源码/dist/ettsc root@音箱IP:/data/ettsc
ssh root@音箱IP 'chmod +x /data/ettsc'
# 自检（应输出 Sec-MS-GEC v2 ... handshake OK, HTTP 101）
ssh root@音箱IP '/data/ettsc probe'
```

在 Web 面板「语音播报」页选「设备端 ettsc」档，并确认配置（写入 `/data/native_first.env`）：

```
TTS_ENGINE=device
DEVICE_TTS_BIN=/data/ettsc
DEVICE_TTS_VOICE=zh-CN-YunjianNeural
DEVICE_TTS_GEC_VERSION=2-143.0.3650.75
```

## 版本过期（403）怎么办

EdgeTTS 的 `Sec-MS-GEC-Version` 跟 Chromium 版本走，微软抬高最低版本会 403。本实现把版本号/UA/Origin 做成配置项，**过期只改配置、不用重编**：

- `ETTSC_GEC_VERSION`（默认 `2-143.0.3650.75`）
- `ETTSC_UA`、`ETTSC_ORIGIN`

Web 面板里对应 `DEVICE_TTS_GEC_VERSION` 等字段。取最新值的方法见 `ettsc源码/README.md` 末尾（pip download edge-tts 查 constants.py）。

## 已知校验值（供对照）

PR #8 作者修复版真机部署记录的产物 SHA-256：
```
6f932697c0f7f6d66ea0577f202455cbd0ee036b5801ae4cd938980193f8fbd2
```
（注：这是作者当时的构建产物；你重新编译因工具链版本不同哈希可能不同，属正常。）

## 来源与许可

- 项目：https://github.com/open-speaker-llm/xiaomi_ai_llm
- ettsc 源码目录：`device/ettsc/`（完整拷贝，含 README / NOTICE.edge-tts.md）
- 许可：本仓库自有代码 MIT；`src/gec_v2.rs` 为 LGPLv3；`vendor/edge-tts` 为 GPL-3.0。详见 `ettsc源码/NOTICE.edge-tts.md`。
