# 鸿蒙真机：加载页面、抓日志、量线程

这里的命令在 2026-11-26 用 NBMotorSetMore 和一台鸿蒙开发机逐条跑过。`<ROOT>` 指本 skill 的根目录（`SKILL.md` 所在目录），调用时换成绝对路径。

## 动手前的约束

- 操作手机前在对话里说一声要做什么，用户可能同时在用这台手机。
- 不要解锁手机。屏幕锁了就停下来等用户。
- 只点和任务有关的入口，避开车辆控制类的按钮（滑动开机、感应解锁等）。
- 改过的设备状态（RN配置、hilog 限流、临时文件）测完立刻改回或删掉。

## 工具

```bash
HDC=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc
BUNDLE=cn.ninebot.ninebot.hm

$HDC list targets                                   # 设备在线
$HDC shell "pidof $BUNDLE"                          # App 进程，不在前台时先确认它还活着
$HDC shell "snapshot_display -f /data/local/tmp/s.jpeg"
$HDC file recv /data/local/tmp/s.jpeg /tmp/s.jpeg    # 截图，1316x2832
$HDC shell "uitest uiInput click 1050 1642"          # 点击，坐标是物理像素
$HDC shell "uitest uiInput keyEvent Back"            # 返回
$HDC shell "uitest uiInput text NBMotorSetMore"      # 向已聚焦的输入框输入
$HDC shell "uitest dumpLayout -p /data/local/tmp/layout.json"   # 导出组件树，再用 file recv 取回
```

- 截图和导出后删掉设备上的临时文件：`$HDC shell "rm -f /data/local/tmp/s.jpeg"`。
- 首页是 Kuikly 页面，组件树里看不到它的文字，定位首页上的入口要看截图。RN 页面里的文字在组件树的 `originalText` 字段里，坐标在 `bounds`。
- 一条 `hdc shell` 要 0.25~0.5 秒，连续操作时把这个延迟算进去。

## 两种加载形态

| 形态 | 怎么进 | `__DEV__` | 适合 |
| --- | --- | --- | --- |
| 打进 App 的包 | 从首页正常进入，例如首页的「更多功能」 | 关 | 验收真实形态，和线上一致 |
| Metro 包 | 悬浮球 → NBKit →「RN配置」 | 开 | 快速迭代，能看到 rn-runtime 里 `__DEV__` 日志 |

RN配置页有三个输入框和一个「保存IP」、一个「打开RN模块」按钮：

1. IP 填 Mac 在手机所在网络的地址，点「保存IP」。
2. 模块名填业务模块名（如 `NBMotorSetMore`），端口填 Metro 的端口（默认 8081）。
3. 点「打开RN模块」，直接从 Metro 打开这个模块。

- 模块名改成业务模块以后，从首页进「更多功能」走的也是 Metro。
- 配置存在 `rn_host`、`debug_http_module_name`、`debug_http_port` 三个键里。动手前把这页原来的值记下来，测完改回。
- 改输入框时注意点击会把光标放在点击的位置：点在文字末尾用 `keyEvent 2055`（退格）往前删，或点在开头用 `keyEvent 2071`（向前删除）往后删。改完用 `dumpLayout` 核对。
- Metro 那边先确认在发新包（`SKILL.md` 第 4 节的 `curl`）。刚重置缓存的 Metro 第一次构建大包会超过 App 的加载超时，先 `curl` 一次预热。

## 抓日志

```bash
$HDC shell "hilog -Q pidoff"            # 关掉按进程的限流
$HDC shell "hilog" > /tmp/capture.log 2>&1 &
hilog_pid=$!
# … 操作手机 …
kill $hilog_pid
$HDC shell "hilog -Q pidon"             # 恢复限流
```

- 只要当前缓冲的话：`$HDC shell "hilog -x" > /tmp/capture.log`。缓冲不大，事后回捞多半已经被冲掉，要边操作边抓。
- 关了进程限流，高峰期仍可能丢少量行。日志里的 `LOGLIMIT: N line(s) dropped` 给出了丢的数量，据此判断计数够不够准。

## 日志里看什么

| 要看的 | 搜什么 | 备注 |
| --- | --- | --- |
| JS 的 `console.log` | `#RNOH_JS` | 不是 `JSAPP` |
| JS 线程卡在同步原生调用 | `ArkTSTurboModule::callSync: execution time` | 只记录超过 2ms 的，形如 `… execution time — 11 ms (Appearance::getColorScheme)` |
| RN 发起的桥调用 | `report func info source=RN` | 同一行带 `caller=`、`method=`、`success=`、`totalTime=`（毫秒） |
| 页面栈 | `preparePageConfig route=`、`load success module=… totalCost=`、`destroyRNInstance module=` | |
| 注入的触摸 | `UiTestKit_Server … Add touchItem` | `pressed:1` 按下，`pressed:0` 抬起，带坐标 |
| RN 页面收到的触摸 | `TouchEventDispatcher::sendEvent` | |
| 丢了多少行 | `LOGLIMIT` | |

2026-11-26 之前的包每次桥调用还会打一行 `callNative delegate … func=`。这行后来为了减轻主线程负担删掉了，新包里用 `report func info source=RN` 计数，两者数量基本一致。

在 Mac 上汇总：

```bash
export LC_ALL=C

# 各函数的桥调用次数和原生处理总耗时
grep -o "report func info source=RN.*" /tmp/capture.log \
  | sed -E 's/.*method=([A-Za-z0-9_]+).*totalTime=([0-9]+).*/\1 \2/' \
  | awk '{n[$1]++; t[$1]+=$2} END {for (m in n) printf "%5d 次 %7d ms  %s\n", n[m], t[m], m}' | sort -rn

# JS 线程阻塞在哪些同步调用上
grep -o "callSync: execution time.*" /tmp/capture.log \
  | sed -E 's/.*execution time[^0-9]*([0-9]+) ms \((.*)\)$/\2 \1/' \
  | awk '{n[$1]++; t[$1]+=$2} END {for (m in n) printf "%5d 次 %7d ms  %s\n", n[m], t[m], m}' | sort -rn

# 进页耗时，只有 Metro 包才有
grep "#RNOH_JS" /tmp/capture.log | grep "ProtocolPage"
```

## 量线程

```bash
python3 <ROOT>/scripts/thread_cpu.py --duration 15 --interval 0.5
```

- 在点进页面前两三秒启动，让它覆盖整个进页过程。
- 每轮列出最忙的几个线程。主线程带「(主线程)」标记，JS 线程是 `RNOH_JS`，只在 RN 页面存活期间存在。
- 一轮扫描约 0.3 秒，所以实际间隔比设定值长这么多，百分比按真实间隔算。
- 怎么判读：进页头一两秒 JS 线程高是正常的，它在执行 JS 和渲染。之后 JS 线程降下来了、主线程还接近 100%，点击没反应的原因就在主线程，不要去改 JS。
- 想确认「JS 线程是在算还是在等」，对照上面 `callSync` 那条的汇总：JS 线程 CPU 不高但卡了很久，时间就是花在这些同步调用上。

## 改了鸿蒙宿主之后

新增或修改桥函数（例如给 `trackEvents` 加原生实现）时，RN 侧和宿主要一起改，宿主改完要重新编译，新桥函数才存在。

```bash
cd /Users/ninebot/Desktop/Work/ninebot-rn/harmony-app
DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk \
  node /Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw.js \
  --mode module -p product=default assembleHap --no-daemon
```

- 产物是 `entry/build/default/outputs/default/entry-default-signed.hap`。增量编译约半分钟。
- 只编译单个模块的写法（`-p module=xxx@default assembleHar`）在 `commontools` 上会报找不到 `BuildProfile`，直接跑整工程。
- 手机上的 App 还是旧的时，RN 侧新增的桥调用拿不到结果。RN 侧要能回退到逐条调用，并校验返回的形状（见 `SKILL.md` 的坑）。
- 装包会替换手机上的 App，要先征得用户同意再装。
- 宿主仓库里用户自己未提交的改动不要带进提交。提交格式 `[type](scope): 描述`，桥相关的 scope 用 `rn`。

## 一次参考测量

2026-11-26，旧版 rn-runtime、打进 App 的包：从首页点「更多功能」，停留 12 秒再返回。

- 进页头 1.5 秒 JS 线程 84%，随后主线程 84%~100%；返回后主线程还会满载约 4 秒。
- 全程 23.6 秒里主线程忙 15.3 秒，JS 线程忙 3.3 秒。
- 桥调用 521 次，其中 `trackEvent` 371 次。
- `Appearance::getColorScheme` 同步调用 95 次，共 2041ms。
