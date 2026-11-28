---
name: midscene-ios
description: 启动并排查 Midscene iOS 自动化环境，通过 go-ios 启动 WebDriverAgent、使用 iOS Playground、安装官方 Midscene Skills，或创建和运行 @midscene/test iOS 测试项目。用户提到 WDA、ios tunnel、ios forward、ios runwda、@midscene/ios-playground、Midscene iOS 真机自动化或 iOS E2E 测试时使用。
---

# Midscene iOS 自动化

## 目标

先让 WDA 在 `localhost:8100` 就绪，再启动 Playground 或测试项目。把设备连接、模型配置和测试项目分开处理，任何一步失败都读取对应日志，不盲目重跑。

## 前置检查

- 使用 macOS、Xcode Command Line Tools、go-ios CLI `ios`、`lsof`、Node.js `^20.19.0 || ^22.12.0 || >=24.0.0` 和 pnpm。
- 真机通过 USB 连接并信任电脑；开启开发者模式，按系统要求重启；在「设置 → 开发者 → Enable UI Automation」启用 UI Automation。
- 确认 WDA 已完成开发者证书签名，版本 >= 7.0.0。本 Skill 的脚本只启动已可用的 WDA，不负责构建或签名。
- 多设备时设置 `GO_IOS_UDID`。脚本会将其显式转换为 `--udid=<UDID>`，避免 `sudo` 过滤环境变量。

## 启动 WDA

从当前 Skill 目录运行：

```bash
./scripts/start-wda.sh
```

从其他目录运行时，使用该脚本的绝对路径。

本仓库已配置全局命令时也可直接运行：

```bash
start-ios-wda
```

脚本执行以下流程：

1. 后台执行 `sudo ios tunnel start`，记录 `sudo` 内实际隧道子进程的 PID，等待 tunnel 可用。
2. 确认 8100 未被占用，后台执行 `ios forward 8100 8100`，并确认监听进程就是本次启动的 forward。
3. 后台执行 `ios runwda --log-output=-` 并等待，保证脚本收到信号时能立即清理 WDA。
4. 脚本退出或收到 `Ctrl+C` 时，按 WDA、forward、tunnel 顺序清理本脚本启动且身份核验一致的进程；TERM 无响应时有界升级到 KILL，不终止不认识的进程。隧道探测有超时，清理时的 `sudo` 不交互索要密码。

保持脚本运行，在另一个终端检查：

```bash
curl -fsS http://localhost:8100/status
```

只有返回 JSON 中 `"ready": true` 才表示 WDA 就绪。连接拒绝时确认脚本仍在运行；`ready: false` 时检查设备、签名和 WDA 日志。若 8100 已被其他进程监听，脚本会直接退出，不会终止该进程。

### 手动分终端执行

`ios tunnel start` 和 `ios forward 8100 8100` 都会常驻，必须分别保持运行，不能按顺序写在同一个前台终端里。

终端 1：

```bash
sudo ios tunnel start
```

终端 2：

```bash
ios forward 8100 8100
```

终端 3：

```bash
ios runwda
```

多设备时给三条命令都追加 `--udid=<UDID>`，例如 `sudo "$(command -v ios)" tunnel start --udid=<UDID>`；不要只依赖 `sudo` 前的 `GO_IOS_UDID` 环境变量。

若 `sudo ios` 报命令不存在，而普通终端可以运行 `ios`，使用绝对路径：

```bash
sudo "$(command -v ios)" tunnel start
```

## 启动 iOS Playground

WDA 就绪后运行：

```bash
pnpm dlx @midscene/ios-playground
```

使用终端输出的本地地址，按页面提示配置模型和 WDA 地址 `localhost:8100`。需要模型配置时使用以下环境变量，不要把 API Key 提交到仓库：

```bash
MIDSCENE_MODEL_API_KEY="your-api-key"
MIDSCENE_MODEL_NAME="model-name"
MIDSCENE_MODEL_BASE_URL="https://..."
MIDSCENE_MODEL_FAMILY="family-identifier"
```

## 安装官方 Midscene Skills

用户明确要求安装时执行：

```bash
npx skills add web-infra-dev/midscene-skills
```

该命令会安装并运行第三方包。先确认用户授权，不自动安装；安装后按官方 iOS Skill 的 CLI 流程操作。

## 创建 iOS 测试项目

在目标父目录执行：

```bash
pnpm dlx @midscene/test create my-tests \
  --platform ios \
  --package-manager pnpm
cd my-tests
```

复制并配置模型与设备环境：

```bash
cp .env.example .env
```

至少配置模型变量，以及本地 WDA 连接：

```dotenv
MIDSCENE_MODEL_API_KEY=
MIDSCENE_MODEL_NAME=
MIDSCENE_MODEL_BASE_URL=
MIDSCENE_MODEL_FAMILY=
WDA_HOST=localhost
WDA_PORT=8100
```

先验证模型，再运行测试：

```bash
pnpm exec midscene-test model verify
pnpm test
```

测试报告默认输出到 `midscene_run/report/`。编写用例前读取项目生成的 `midscene-node-spec.ios.md` 和现有 `cases/`，保留模板中的初始化和清理步骤。

## 排障

- **tunnel 超时或退出**：查看脚本打印的 `ios-wda.*/tunnel.log`；确认设备信任、开发者模式和 `GO_IOS_UDID`。
- **8100 转发失败**：查看 `forward.log`，并用 `lsof -nP -iTCP:8100 -sTCP:LISTEN` 检查占用。不要直接终止不认识的进程。
- **WDA 启动失败**：查看 `tunnel.log`、`forward.log` 和终端中的 WDA 输出；优先处理签名、开发者证书、设备不受信任或 UI Automation 未开启。
- **Playground 连不上**：重新检查 `http://localhost:8100/status`，确认 WDA 已就绪且 Playground 使用同一端口。
- **模型验证失败**：检查 `.env` 中的模型名、API Key、Base URL 和 Family；`.env` 优先于终端同名变量。

## 官方资料

- [Midscene 文档](https://www.midscenejs.com/zh/)
- [iOS 环境配置](https://www.midscenejs.com/zh/platforms/ios)
- [Midscene Skills](https://www.midscenejs.com/zh/skills)
- [创建 Midscene Test 项目](https://www.midscenejs.com/zh/midscene-test/use)
