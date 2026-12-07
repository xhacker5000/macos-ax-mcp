# macos-ax-mcp

一个 Swift 单文件二进制，零依赖的 MCP server。让本地的 coding agent（Claude Code、Antigravity 或任何 MCP 客户端）直接看到、直接操作你正在用的那个 Chrome：所有标签页、实时 DOM、console、network 都能拿到，浏览器外面那层 macOS 原生界面也能处理。不需要装浏览器扩展。

[English](README.md)

![能力概览](docs/images/zh-1-overview.png)

agent 通过 MCP stdio 调用 macos-ax-mcp。浏览器里的事走 Chrome DevTools Protocol（CDP），直连你正在运行的 Chrome；浏览器管不到的原生弹窗和其他 App，走 macOS 的 Accessibility。

## 设计哲学

Accessibility 只是手段，目标很简单：我跟 agent 说帮我看看这个页面，它看到的应该和 DevTools 看到的一样，而且就是我已经开着的那个浏览器，带着我的登录态、我的标签页。这个工具里的每个设计都服务这一句话。

1. **开源是为了信任。** 一个能读你所有已登录标签页的工具，不该是黑盒。整个项目 4100 多行 Swift，没有任何第三方包，一个晚上能读完，读完自己编译，不用信我发的二进制。
2. 直接跟平台对话，不要中间商。扩展跑在沙盒里，传文件有大小上限，要单独登录，还会掉线。Chrome 自己就带一套一等公民的自动化协议（CDP），macOS 也有一套原生界面接口（AXUIElement），这个工具两套都原生说。
3. 确定性，不靠看图猜。没有截图再识别的循环，没有 OCR。每个动作都是基于协议状态的状态机，失败时给错误码和每一步的 trace。截图功能是给人看的，不拿来做决策。
4. 你的标签页归你。读随便读。凡是会改动你自己开的页面的操作（点击、输入、跳转、滚动、悬停、拖拽、上传、关闭），工具直接拒绝并返回 `ERR_USER_TAB_PROTECTED`，除非 agent 传 `confirm_user_tab: true`，而这个参数只有你点头之后它才能传。agent 干活用它自己开的标签页（`browser_open_tab`）。这条规则写死在二进制里，不靠提示词自觉。
5. 小，可复现。只用 Swift 和 Apple 自带框架，离线也能确定性编译。通用二进制（arm64 和 x86_64），macOS 14 以上不装 Xcode 也能跑。
6. 出错要大声。stdout 只走 JSON-RPC 帧，启动时把 fd 1 重定向到 stderr，任何误打的 print 都污染不了协议流。工具出错一律返回结构化的 `error_code` 和 `error_detail`，进程不会因为某个工具失败而挂掉。
7. 真实键鼠输入是稀缺资源。系统级模拟按键要占前台，还不能锁屏，所以只当最后手段。浏览器里的输入走 CDP，可信，后台也能做；涉及输入法的文本走 `Input.insertText` 或剪贴板，从不模拟逐个字符按键。

## 能做什么

![工具清单](docs/images/zh-2-tools.png)

### 浏览器（CDP，后台可用）

| 工具 | 作用 |
|---|---|
| `browser_list_tabs` | 所有窗口、所有用户配置的标签页，标出你前台正在看的那个 |
| `browser_read_page` | 默认 `snapshot`（紧凑语义大纲 + 短引用 `[e1]`，视口/可见性过滤、`scope`/`query`、重复卡片自动表格化分页 `fold_lists`/`list_limit`/`list_offset`、增量 `diff=true`），以及 `elements`（带 `ref`、`selector`/`query`）、`text`、`html`、`frames` |
| `browser_console` | console 输出、未捕获异常、浏览器日志。连接之前打的日志也能拿回来，Chrome 会把缓存重放一遍；扩展的噪音默认过滤 |
| `browser_network` | 请求的状态码、类型、大小、耗时、失败原因；默认仅返回 `XHR`/`Fetch`/`Document`（静态资源可传 `include_static=true` 或 `resource_types`）；取响应体支持本地 JSON `extract` 裁剪（如 `data.cars[0:10].{name,price}`） |
| `browser_screenshot` | 可视区、整页或单个元素，存成 PNG 或 JPEG |
| `browser_eval` | 执行 JS，自动等 Promise |
| `browser_wait_for` | 等元素出现或消失、等文字、等网址变化、等 JS 条件成立，不用写死等待时间 |
| `browser_open_tab` / `browser_close_tab` | agent 自己的标签页，默认独立窗口，不抢键盘焦点 |
| `browser_navigate` | 打开网址、后退、前进、刷新，等加载完成 |
| `browser_click` | 可信鼠标事件（`isTrusted=true`），支持短 `ref`/CSS 选择器/坐标，先滚到可见，被遮挡就拒绝，默认自动附带增量 DOM diff（`return_diff=true`） |
| `browser_type` | 用 `Input.insertText` 输入（支持 `ref`/选择器），任何语言，输入法安全，可先清空/回车，默认自动附带 diff（`return_diff=true`） |
| `browser_key` | 回车、Tab、方向键，`cmd+a` `cmd+c` `cmd+v` `cmd+x` `cmd+z` 映射成真正的编辑命令；默认自动附带 diff（`return_diff=true`） |
| `browser_scroll` | 上下滚、到顶到底、把元素滚到可见（支持 `ref`/选择器）；无限滚动加载不出新内容时自动停；默认自动附带 diff（`return_diff=true`） |
| `browser_hover` | 真实鼠标移动（支持 `ref`/选择器/坐标），打开悬停菜单和提示框；默认自动附带 diff（`return_diff=true`） |
| `browser_drag` | 网页原生拖放和按住拖动，支持 `from_ref`/`to_ref`、选择器或坐标 |
| `browser_upload_file` | 把本地文件挂到 `<input type=file>`（支持 `ref`/选择器），不弹文件选择框。50 MB 用时 0.04 秒，几 GB 也没问题 |
| `browser_batch` | 一次下发 1..30 步确定性操作（`click`/`type`/`key`/`scroll`/`hover`/`wait`/`navigate`），任一步失败立刻中止并附带恢复用紧凑 `snapshot` |

指定标签页可以用 id、标题或网址的片段，或者 `active`，表示 Chrome 前台窗口里正在显示的那页（通过 Accessibility 识别）。读取、执行 JS、点击、输入、悬停、拖拽、滚动、等待、批量宏、上传都可以加 `frame` 参数，直接在 iframe 里操作，**跨域 iframe 也行**，坐标会自动换算到整页。

### 极致低 Token 浏览器自动化

复杂列表/OTA 页面（多级导航、隐藏弹窗、50+ 重复卡片）如果每轮都吐完整 DOM JSON，很容易烧掉上百万 Token。`macos-ax-mcp` 在协议与执行层做了端到端压缩：

- **紧凑语义快照 + 短引用 `ref`**：`browser_read_page(mode="snapshot")` 输出极简缩进大纲与短引用（`[e1]`、`[e2]`），默认过滤不可见/视口外元素，支持 `scope`/`query` 以及重复卡片自动折叠分页（`fold_lists`、`list_limit`、`list_offset`）。
- **增量 DOM Diff**：`browser_read_page(diff=true)` 与动作工具（默认 `return_diff=true`）在短暂 DOM 静默后自动只返回变更行（`+`/`-`/`~`）或 `(unchanged)`，告别“一动作一全量读取”。
- **批量宏与 API 直取**：`browser_batch` 一次完成多步确定性操作；`browser_network(body_for_request_id, extract=...)` 直接按路径/字段投影裁剪 JSON，无需把 200 KB 原始响应塞进上下文。
- **实测基准（`TokenBenchmarkTests` 10 步 50 车型租车流程）**：首屏单次观测 **47,035 → 853 字符（55x）**；多轮累计上下文 **约 168 万 → 3.8 千 Token（>400x）**。

### macOS 原生（Accessibility 和 CGEvent）

| 工具 | 作用 |
|---|---|
| `os_check_health` | 辅助功能授权状态、系统版本，告诉你该给哪个宿主进程授权 |
| `os_list_windows` | App、窗口、打开着的 sheet 和文件对话框 |
| `os_ax_snapshot` | 裁剪过的 AX 树，带临时元素 id |
| `os_ax_interact` | 按下、设值、聚焦、点中心，带多级回退 |
| `os_handle_file_dialog` | 处理已经弹出的 NSOpenPanel，用前往文件夹加剪贴板粘贴，CDP 上传用不了的时候兜底 |

## 适合什么场景

![使用场景](docs/images/zh-3-scenarios.png)

- 这个页面上有什么，为什么坏了。一次把你正在看的那页的 DOM、console 报错（包括页面加载时的）、失败的请求全拿到。
- 往创作者平台传大视频。`browser_upload_file` 只把路径交给 Chrome，文件字节不经过 agent，也不经过扩展。
- agent 在你旁边干活。它开自己的窗口，在里面点和输入，没你同意碰不了你的标签页。
- 一台时刻待机的 Mac 当 agent 执行节点。把同一份通用二进制拷到一台老 Intel Mac 上（`HOST=节点别名 scripts/deploy_remote.sh`），通过 SSH 调用。
- 浏览器够不着的原生界面：系统文件对话框、权限弹窗、其他 App。

## 安装

编译好的通用二进制在 [Releases](https://github.com/xhacker5000/macos-ax-mcp/releases)。它是 ad-hoc 签名，没有经过 Apple 公证，下载后要执行 `xattr -d com.apple.quarantine macos-ax-mcp`。也可以按下面的步骤自己编译。

```bash
git clone https://github.com/xhacker5000/macos-ax-mcp && cd macos-ax-mcp
swift build -c release --arch arm64 --arch x86_64
install -m 0755 .build/apple/Products/Release/macos-ax-mcp ~/.local/bin/macos-ax-mcp

# 注册到 Claude Code，所有项目可用
claude mcp add -s user macos-ax -- ~/.local/bin/macos-ax-mcp
```

通用 MCP 配置：

```json
{ "mcpServers": { "macos-ax": { "command": "/Users/you/.local/bin/macos-ax-mcp", "args": [] } } }
```

### 打开两个权限

1. Chrome：打开 `chrome://inspect/#remote-debugging`，勾选 Allow remote debugging for this browser instance（Chrome 144 以上）。不用另开配置，不用重启浏览器。
2. macOS 辅助功能（只有 `os_*` 工具需要）：系统设置，隐私与安全性，辅助功能，打开启动这个 server 的 App（终端、iTerm2、IDE）。不确定是哪个，跑一下 `macos-ax-mcp --cli check-health`，它会告诉你。

### 命令行调试

```bash
macos-ax-mcp --cli check-health
macos-ax-mcp --cli list-tools
macos-ax-mcp --cli call browser_list_tabs
macos-ax-mcp --cli call browser_read_page '{"tab":"active","mode":"snapshot"}'
```

## 代价和限制

- Chrome 每个新的调试连接都要你点一次允许，所以工具只建一条，一直用下去。第一次调用浏览器工具时，会在后台拉起一个常驻小进程（keeper），握住这条已经允许的连接，之后所有 agent 会话和命令行调用都共用它：Chrome 每启动一次只点一次，不是每个会话点一次。agent 自己开过的标签页跨会话也记得。Chrome 退出时 keeper 跟着退出。它只在 `~/Library/Application Support/macos-ax-mcp/` 下的本地 socket 上监听（权限 0600，并核对对方进程的用户），只有你自己的账户能用。`macos-ax-mcp --cli keeper-status` 和 `keeper-stop` 可以查看和停止它，设环境变量 `MACOS_AX_MCP_CDP_DIRECT=1` 可以关掉这个机制。连接期间 Chrome 顶部会显示正受到自动测试软件控制。
- 调试开关权限很大。开着的时候，本机任何程序都能申请控制你的浏览器，只是每次都要你点允许。不用的时候关掉。
- 隐藏的后台标签页不响应输入。Chrome 不处理隐藏标签页的鼠标和键盘事件，所以 `browser_open_tab` 默认开独立窗口；对隐藏标签页点击会立刻返回 `ERR_TAB_HIDDEN`。读取、截图、network 在哪都能用。
- 只在本机。它跑在你的 MCP 客户端所在的机器上，不是云服务。
- 原生对话框那条路是兜底。`os_handle_file_dialog` 要占前台、不能锁屏，在 macOS 26 上还没完整验证。上传优先用 `browser_upload_file`。

## 开发

```bash
swift build && swift test          # 50 个测试：协议帧、剪贴板、裁剪、快照/Diff/批量宏/网络提取/Token 基准
open scripts/e2e_file_upload_test.html      # 手动上传测试页，显示文件名、MIME、精确字节数
open scripts/e2e_car_rental_benchmark.html  # 50 车型 OTA 租车基准测试页（弹窗、筛选、预订抽屉）
```

需要 Swift 5.9 以上、macOS 14 以上。MIT 协议。
