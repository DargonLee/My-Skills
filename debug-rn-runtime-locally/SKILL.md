---
name: debug-rn-runtime-locally
description: 以 NBMotorSetMore 等同级业务模块为宿主，在本地联调 rn-runtime（npm 包 @ninebot/rn-dynamic）：把业务模块切到 file: 本地引用，改 rn-runtime 的 src 后构建并同步进业务模块的 node_modules，再用业务模块和鸿蒙真机验证，量桥调用次数和线程忙碌，最后发布并切回版本号。只要用户提到本地引用或本地调试 rn-runtime / rn-dynamic、在 NBMotorSetMore 里联调或修问题要进 rn-runtime 源码、yarn sync 或 ref:local、改了 rn-runtime 不生效、动态页进页慢或点击没反应要在真机上量，就用本 skill，即使用户没说「本地调试」。
---

# 用业务模块本地联调 rn-runtime

rn-runtime 是 npm 包 `@ninebot/rn-dynamic`，业务模块通过 `node_modules` 使用它，平时改了 rn-runtime 的源码，业务模块是看不到的。本地联调做四件事：把业务模块的引用切到 `file:../rn-runtime`；改 `src/` 后构建，把产物覆盖进业务模块的 `node_modules`；在业务模块和真机上验证；验证通过后发版，切回版本号引用。

业务模块自己的约定（页面放哪、协议怎么调、怎么验收）在它自己的知识库里，这里不重复，只管 rn-runtime 和业务模块之间的这一段。

## 位置

| 角色 | 路径 | 备注 |
| --- | --- | --- |
| rn-runtime | `/Users/ninebot/Desktop/Work/ReactNativeModules/rn-runtime` | `develop` 上可以直接提交；在 `release` 上先开 `feature/<主题>` |
| 业务模块 | 同级的 `NBMotorSetMore`，还有 `NBEbikeSetMore`、`nbsmartlight` 等 | 当前在 `release`；`package.json` 里的 `file:` 引用是调试状态，不提交 |
| 宿主 App | `/Users/ninebot/Desktop/Work/ninebot-rn/` 下的 `harmony-app`、`ios-app`、`android-app` | 只有改原生桥时才动；鸿蒙的提交格式是 `[type](scope): 描述` |

下面的命令默认在 rn-runtime 根目录执行，要进业务模块时会写明。

## 1. 开工前看清现状

```bash
cd rn-runtime && git status --short && git branch --show-current && yarn ref:status
cd ../NBMotorSetMore && git status --short
```

- `ref:status` 列出所有依赖本包的项目。`[本地调试]` 表示已经切到 `file:`，「切回将恢复」是切换时记下的原版本号。
- 业务模块里除了 `package.json` 以外的未提交改动是用户自己的工作，保留，不提交。
- 要进业务模块修问题时，先读它的 `AGENTS.md` 和 `.agent/README.md`。

## 2. 接上本地引用

`ref:status` 已经显示 `[本地调试]` 就跳过这一步。没有的话：

```bash
yarn ref:local --only NBMotorSetMore
```

`--only` 必填，免得把别的项目一起切了。调试期间不要在业务模块里跑 `yarn install`，它会把 `file:` 写进 `yarn.lock`，发版时容易被带出去。

确认接上了：

```bash
diff -rq lib ../NBMotorSetMore/node_modules/@ninebot/rn-dynamic/lib && echo 一致
```

## 3. 改代码、构建、同步

1. 改 `src/`。不写注释：仓库规定新代码零注释，改到的旧注释顺手删，细则在 `docs/rules.md`。
2. 跑单测：

   ```bash
   npx jest --watchman=false --modulePathIgnorePatterns '<rootDir>/.claude/'
   ```

   仓库目录里有一个不能删的旧 worktree，不加这个参数会报 Haste 重复的 `@ninebot/rn-dynamic`。只跑单个文件时把路径放在最前面（`npx jest __tests__/x.test.ts --watchman=false --modulePathIgnorePatterns …`）：这个参数会把它后面的参数一起当成忽略规则，测试文件自己反而被忽略，看起来像整套都跑了。`NBMediaSpeakerJumpCard`、`NBWechatIotJumpCard` 有几条改动前就红的用例，动手前先跑一遍记下数量。
3. 同步到业务模块：`yarn sync:local`。它先构建，再把 `lib/` 拷进所有本地引用它的项目。`lib/` 已经是最新的话加 `--no-build`；只同步一个项目加 `--only NBMotorSetMore`；rn-runtime 自己的依赖变了才用 `--install`。
4. 再跑一次第 2 步末尾那条 `diff`，确认拷过去的是当前代码。

同步是覆盖拷贝，不是软链。rn-runtime 如果停在别的分支或 detached HEAD 上，拷过去的就是那个版本的代码，同步前先确认分支。

## 4. 验证

从省事的往费事的选，能回答问题就停。

- **rn-runtime 单测和 example**：不依赖业务模块，适合组件、协议编译、读写逻辑。example 加载的是 `lib/`，改完 `src/` 要先 `yarn prepare`。example 里建页面的方法见项目 skill `rn-dynamic-demo-page`。
- **业务模块 + Metro**：在 `NBMotorSetMore` 里 `yarn start`，改业务代码即时生效。`__DEV__` 是打开的，rn-runtime 里 `__DEV__` 门控的日志能看到。Metro 发的就是同步过去的 `node_modules/@ninebot/rn-dynamic`。
- **真机**：进页耗时、桥调用次数、线程忙碌只能在真机上量。鸿蒙的步骤见 [references/harmony-device.md](references/harmony-device.md)。iOS、Android 的同步方式相同，但这两端的真机步骤这里没有覆盖，运行方式看业务模块的 README。
- **改了原生桥**：新增或修改桥函数时，RN 侧和宿主一起改。鸿蒙宿主的编译和装包注意事项在 references/harmony-device.md 的「改了鸿蒙宿主之后」。手机上还是旧包时，RN 侧要能回退到逐条调用。

Metro 发的是不是新代码，用改动里的特征串核对，不要凭感觉：

```bash
curl -s 'http://127.0.0.1:8081/index.bundle?platform=harmony&dev=true&minify=false' | grep -c '改动里的一个字符串'
```

## 5. 量效果

进页慢、点击没反应这类问题，先拿到数据再改代码。这类问题里「感觉是哪里慢」经常是错的：2026-11-26 的排查中 JS 线程早就闲下来了，真正堵住点击的是主线程。

- **对照**：同一台设备、同一个流程，改动前后各跑一遍。改之前先存一份 `lib/` 副本当基线，对照时只替换业务模块里的 `node_modules/@ninebot/rn-dynamic`。不要用 `git stash` 做对照，它会动工作区里用户自己的改动。
- **桥调用**：从 hilog 里按函数名数次数、算原生处理耗时，命令见 references/harmony-device.md。
- **线程**：`python3 <ROOT>/scripts/thread_cpu.py --duration 15`，每轮列出最忙的线程。`<ROOT>` 是本 skill 的根目录。JS 线程叫 `RNOH_JS`，只在 RN 页面存活期间存在。
- **进页耗时**：Metro 包看 `[ProtocolPage] 🏁 ready … total=`；打进 App 的包没有 `__DEV__` 日志，看 `load success module=… totalCost=` 和页面栈日志。
- 每个数字至少跑两遍再下结论，单次几百毫秒的差异多半是噪声。

### 页面堵塞 / BLE 死读

ready 慢、批量 item-timeout、inner_ok=false，先怀疑死读指令，主动提议剔除实验定位，不要停在分析结论：

1. 圈嫌疑：`inner_ok=false` 的节点、item-timeout N/M 的批成员。pending WARN 单独不算嫌疑——看门狗把排队时间也计入，先对照这批节点随后落地是否 inner_ok=true；全 true 是整轮慢（鸿蒙每批 BLE 往返慢 + 批大小 4 串行），优化方向是批大小/读路径，不是剔除。
2. 在业务模块页面 JSON 里 grep 嫌疑节点的 `value.command`（同一条命令会在多个节点/条件里复用）。
3. `cp xx.json xx.json.bak` 备份，用 python 按 command 删掉嫌疑节点块，留同族对照。
4. 杀 App 重启再进页：死读跳过表、item-timeout 冷却都是内存态，不杀会污染对照。
5. 对比 ready 总耗时 / item-timeout 次数 / inner_ok=false 条数，多嫌疑逐族剔除。还原用 `cp .bak`，不要 git checkout（工作区常有其它实验改动）。

死命令分两种形态，责任层不同：秒败 + `Module ID not found` 是配置层（车型模块表没登记这条指令）；约 6s 稳定失败 + fail_reason:None +「动态依赖数据为空」是寄存器层（链路通、车端不回包，根治在固件/车端，RN/Cap 侧零改动）。分不清时用 example 的 BLE Probe 页做三通道对照（cap 直连 / cap 经包 / BLE 直读）。闭环先例：Q5L 47.3→4.3s，NBMotorSetMore 灯光页 90s→3.45s。

加调试日志时沿用仓库的日志风格：不新增「谁谁 slow」的点名行，把节点 id、标题拼进已有的日志行，耗时放行尾；只有看门狗类的（挂起超过 10 秒、JS 线程卡住）才单独成行；调试日志都放在 `__DEV__` 后面。

## 6. 提交

- 调试用的统计和日志是临时代码，提交前删掉。用户说过「调试完再删」的，留在工作区，不提交。
- 同一个文件里正式改动和临时代码混在一起时，只把正式部分送进暂存区，工作区不动：

  ```bash
  # 先在仓库外生成只含正式改动的文件版本
  blob=$(git hash-object -w /tmp/正式版文件.ts)
  git update-index --cacheinfo "100644,$blob,src/path/File.ts"
  ```

- 一个方向一个提交。rn-runtime 用 `type(scope): 中文描述`，只提交自己改的文件，不 push。
- 每个提交都要能独立成立。验证办法是在仓库外开一个临时 worktree，把主仓库的 `node_modules` 软链进去跑测试：

  ```bash
  git worktree add --detach /private/tmp/rnrt_verify <commit>
  ln -s "$PWD/node_modules" /private/tmp/rnrt_verify/node_modules
  (cd /private/tmp/rnrt_verify && npx jest --watchman=false)
  rm /private/tmp/rnrt_verify/node_modules
  git worktree remove --force /private/tmp/rnrt_verify
  ```

  删软链那行不能省，路径末尾也不能带斜杠，否则会删到主仓库的依赖。

## 7. 收尾

- **修复要给别人用**：`yarn beta` 发版（见项目 skill `publish-npm-package`），然后 `yarn ref:remote --published` 切回版本号引用，`yarn ref:status` 确认已经是 `[版本引用]`。
- **放弃实验**：`yarn ref:remote` 恢复切换前的版本。`yarn.lock` 里出现了 `file:` 就加 `--discard-lock`。
- **自己启动的进程**：Metro、watch 模式的同步、日志抓取，自己起的自己停，用户起的不要动。
- **手机**：RN配置页的模块名、端口、IP 改回原值，退出调试页；抓日志前关了限流的话恢复。
- **业务模块**：为调试改的 `fileName`、`localConfig` 按它的 `.agent/dynamic-pages.md` 恢复。

## 修业务模块自己的问题

先判断问题出在引擎还是模块：所有用 rn-runtime 的模块都会遇到的（协议编译、组件、读写链路）改 rn-runtime；只有这个模块遇到的（协议 JSON、actions、页面代码、文案）改业务模块。

- 改业务模块：按它 `AGENTS.md` 和 `.agent/development.md` 的流程走。提交前跑 `yarn type-check` 和改动文件的 eslint，有存量报错，比较的是数量的变化。它没有成型的测试集，不要用 `--passWithNoTests` 当验证通过。
- 改 rn-runtime：按上面的流程修，发版后在业务模块里升级依赖再验收。业务模块里那次依赖升级的提交，等用户决定。

## 常见的坑

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| 鸿蒙上新增的桥函数「调用成功」但没效果 | 鸿蒙对没注册的桥函数不报错，而是正常返回 `{errorCode: '-90404', message: 'native func is nonsupport'}` | 新增桥调用必须校验返回的形状，不符合就回退到逐条调用 |
| 同步后业务模块里是另一个版本的代码 | 同步时 rn-runtime 在别的分支上 | 同步前确认分支，同步后 `diff` 核对 |
| Metro 加载超时，或者发的还是旧包 | 刚重置缓存的 Metro 首次构建很慢；Metro 不一定感知 `node_modules` 里的文件变化 | 先用上面的 `curl` 预热并核对；结果不对就删掉业务模块里的 `node_modules/@ninebot/rn-dynamic`，过几秒再同步，再核对 |
| jest 报 Haste 重复的 `@ninebot/rn-dynamic` | 仓库目录里的旧 worktree | 加 `--modulePathIgnorePatterns '<rootDir>/.claude/'` |
| 真机上看不到 rn-runtime 的调试日志 | 手机正常进页跑的是打进 App 的包，`__DEV__` 是关闭的 | 用 RN配置页从 Metro 加载，或临时去掉 `__DEV__` 判断 |
| 手算线程 CPU 差了 10 倍 | `/proc` 里的 utime、stime 是 10ms 一格 | 用 `scripts/thread_cpu.py` |
| 全量测试比平时多一条红的 `NBHardKeySwitchCard` | 并发时的时序抖动 | 单独跑它确认 |
| 开关写「执行成功」但状态不变 | writeNR 无应答写：原生 send() 后立即合成 success，没有车端确认；日志特征 id/cmd/index=Some(0)、data=[] | 看写后 live 回读（真 BLE 实读，恒旧值即车端没应用）；用 Cap 日志核对 RMW write_data 与帧出队，排除链路后定性车端，RN 侧零改动 |

## 相关文档

- rn-runtime：`AGENTS.md`、`docs/codex-checklists.md`、`docs/rules.md`。命令选项以 `scripts/ref-switch.mjs` 和 `scripts/sync-local.mjs` 的头注释为准。
- NBMotorSetMore：`AGENTS.md`、`.agent/README.md`、`.agent/development.md`、`.agent/dynamic-pages.md`、`.agent/troubleshooting.md`。
- rn-runtime 的项目 skill：`publish-npm-package`、`rn-dynamic-demo-page`、`rn-dynamic-architecture`、`rn-dynamic-module`。
