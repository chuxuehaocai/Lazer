# Lua Plugin 开发说明

## 用 Ritsu 创建和试运行插件

在设置中启用 Ritsu 后，从侧边栏进入聊天。例如，输入「做一个可以按台名搜索的电台 gateway 插件」或「做一个每点一次就加一的插件页面」。Ritsu 可以创建草稿，按文件读取和修改代码，启动预览，再根据调用结果继续修改。每个聊天保存一个插件项目。从历史聊天可以接着开发，也可以新建聊天开发另一个插件。

聊天页右上角的代码按钮打开**插件工作台**。可以手动从音乐平台、主题或交互页面模板开始，编辑源码，点击「试运行 / 热重载」，再用操作名和 JSON 参数调用插件。例如，计数器页面接收 `page_event` 和 `{"page":"counter","id":"tap"}`。开启「Lua 调试控制台」可以直接运行表达式或语句。「查看诊断」显示运行版本、已注册页面、设置、菜单和最近的日志。草稿可以导出为 ZIP，或通过「安装到播放器」交给插件管理器安装。

预览使用独立的 LuaVM。声明了存储权限的插件可以读写临时内存。插件可用 `host.info().developmentPreview` 选择离线测试数据。真实账号、播放器控制和联网权限通过正式安装后的宿主提供。

Ritsu 可以直接调试当前聊天的预览。比如对它说「在计数函数设断点，看实际加了多少，修好后用同一组参数再跑一次」。它可以读取带行号的源码、设置断点、调用入口、步入/步过/步出，按需读取某个栈帧的指定变量，再修改文件并验证结果。每次暂停只返回位置和原因；日志和调用事件按游标分页读取。结束对话回合、重载或切换聊天时会释放调试会话。

### 模块热重载与调试

如果只修改已存在的一个非入口 Lua 模块，工作台会在当前 VM 重新执行模块。入口持有普通导出表的引用时，下一次读取表字段就能看到更新，其他模块的运行状态仍然保留。已经单独保存的函数引用应重新从表中取出。修改入口、清单或多个文件时，工作台会启动新的预览，成功后切换。模块编译或初始化失败时，上一个成功加载的模块仍可调用。初始化代码应尽量只构造导出值，已经发生的日志、注册等副作用不会回滚。

原生和 Web 宿主都在 `host.info().features` 中声明 `lua_dev_modules_v1`。以下接口也可以从插件代码和 Lua 控制台调用。

```lua
-- 对于包内的 lib/stations.lua
local stations = require("lib.stations")
local modules = host.dev.modules()      -- 每项包含 name、loaded、revision
host.dev.reload("lib.stations")         -- 重新执行当前模块的加载函数
host.log("info", "lookup", {stack=host.dev.trace()})
```

`host.dev.reload(name, factory)` 可在当前 VM 临时替换模块加载函数，便于对照测试。要保存修改，请编辑草稿文件。`host.dev.trace()` 返回当前调用栈中的插件文件名和行号。

### 调试正在运行的 Lua 代码

在工作台试运行草稿后，展开「断点与调用栈」。选择源文件，输入可执行语句的行号，添加断点，再执行一次测试调用。暂停时可以查看每一层的文件、行号、函数定义行、程序计数器和局部变量。使用「步入」进入被调用函数，「步过」执行完当前行，「步出」回到调用者，「继续执行」运行到下一个断点。收起调试器会解除断点并恢复执行。等待调试操作的时间不计入当前调用的超时。

开发者控制台支持调试自身的 `console.lua`，也可以用插件 ID 附加到正在运行的 Lua 插件。可用 `/plugins` 查看 ID，`/debug help` 列出指令。下面的例子适用于 Ritsu 的交互计数器模板，把尖括号中的内容替换为工作台显示的插件 ID。

```text
/debug attach <插件 ID>
/debug break main.lua:9
/debug trace calls
/debug call page_event {"page":"counter","id":"tap"}
/debug stack
/debug over
/debug continue
/debug events
/debug detach
```

插件可从 `host.info().features` 检测 `lua_debug_v1`，通过 `host.debug.capabilities()` 查询能力。观测范围是当前 VM 执行的 Lua 代码。异步宿主调用前后的 Lua 栈会保留，宿主 Dart 函数的内部实现和独立协程不支持单步。

| Lua API | 用途 |
| --- | --- |
| `host.debug.stack()`、`host.debug.locals(depth)` | 读取当前 Lua 调用栈或某一层的局部变量。第 1 层是当前函数。表和函数显示类型。 |
| `host.debug.trace(mode)` | `"calls"` 记录调用、返回和异常展开，`"lines"` 另记行事件，`"off"` 关闭追踪。 |
| `host.debug.events(after, limit)` | 按序号增量读取记录。最近 256 个事件包含文件、行号、调用深度和 VM 内的微秒时间。 |
| `host.debug.breakpoint(file,line)`、`host.debug.clear_breakpoint(file,line)` | 添加或移除断点。文件名使用插件包内路径。 |
| `host.debug.pause()`、`host.debug.status()` | 已附加调试器时，在下一条可调试指令暂停；查询断点、追踪模式及暂停原因。 |

`host.log(level, message, fields)` 的记录包含 Lua 调用位置。异常日志在栈展开前采集文件和行号。局部变量在调试器里按需查看，常见凭据名称会做遮盖。

Lazer 的音乐平台和扩展功能以 ZIP 插件安装。插件包必须把 `manifest.json`、入口 Lua 文件和依赖源码放在 ZIP 根目录：

```text
manifest.json
main.lua
netease.lua
README.md
```

清单使用 API 版本 1：

```json
{
  "id": "example.provider",
  "name": "Example Music",
  "version": "1.0.0",
  "description": "A music provider",
  "author": "Your name",
  "entry": "main.lua",
  "apiVersion": 1,
  "provider": "example",
  "capabilities": ["search", "lyrics", "scrobble"],
  "auth": ["cookie"],
  "permissions": {
    "network": ["api.example.com"],
    "socket": ["127.0.0.1:9000"],
    "socketServer": ["127.0.0.1:9001"],
    "websocket": ["socket.example.com"],
    "websocketServer": ["127.0.0.1:11444"],
    "storage": true,
    "filesystem": true,
    "appearance": true,
    "data": ["library", "profile", "history"]
  }
}
```

`id`、`provider` 和版本号必须符合规范；入口与 Lua 模块路径只能使用正斜杠，不能包含 `..`。网络权限只允许 HTTPS，并且请求的主机必须精确匹配 `permissions.network`，或匹配以 `*.` 开头的子域规则。`host.http` 和 `host.http_json` 在真正发出请求前都必须获得网络权限；插件第一次访问声明的网络域名时，客户端会向用户申请网络权限，拒绝后请求不会发出。TCP Socket、WebSocket 连接和服务端监听分别使用各自的权限范围，也必须在建立连接或开始监听前获得用户授权。文件管理权限只允许访问插件自己的文件沙箱，首次读写前单独申请；沙箱禁止路径穿越和符号链接，并限制单文件 4 MB、总量 16 MB。插件 ZIP 最大 16 MB，解压后最大 8 MB，单个文件最大 2 MB。

界面配色权限 `permissions.appearance` 让插件通过 `host.colors` 读取、通过 `host.set_colors` 修改全局强调色。它和设置页里的强调色选择是同一项设置：插件改完以后，设置页显示的就是插件选的颜色，用户手动再改也会立刻覆盖插件的结果。`set_colors{mode="fixed"}` 只切回默认配色，不会清掉用户已保存的自定义色。

入口文件返回一个带 `call(operation, args)` 的表。`args` 和返回值只能是 `nil`、布尔值、数字、字符串、数组或字符串键表：

```lua
local api = require("api")

return {
  call = function(operation, args)
    if operation == "search" then
      return api.search(args.query, args.limit or 30, args.offset or 0)
    end
    error("unsupported operation: " .. tostring(operation))
  end
}
```

客户端启动插件后会调用 `describe`。平台列表、名称、能力与登录方式以 Lua 返回值为准；一个插件可以提供多个平台：

```lua
if operation == "describe" then
  return { providers = {
    { id="example", name="Example Music",
      auth={"qr", "cookie"},
      capabilities={"search", "playlists", "lyrics"},
      loginHint="使用 Example Music 登录",
      cookieHint="粘贴 Example Music Cookie" }
  } }
end
```

后续调用的 `args.platform` 是该平台的 `id`。多平台插件应按这个 ID 分开存储会话。
`auth` 可取 `qr`、`sms`、`password`、`cookie`，客户端只显示已声明的登录方式；
`loginHint`、`cookieHint` 和 `forgotPasswordUrl` 是可选字段。旧单平台插件可以使用
清单内的 provider、capabilities 和 auth 作为兼容描述；新插件应实现 `describe`。

登录操作包括 `session`、`loginCookie({cookie})`、`loginPassword({account,password})`、
`loginCaptcha({phone,captcha})`、`sendCaptcha({phone})`、`qrKey`、`qrUrl({key})`、
`qrCheck({key})` 和 `logout`。认证成功返回 `{id,name,avatarUrl}`，未登录返回 nil；
失败的登录尝试应保留之前有效的凭据。`qrUrl` 可直接返回二维码 URL 字符串，亦可返回包含
`{url, code, hint, actionUrl}` 的 table（适用于 OAuth 设备授权码流，可在 UI 展示验证码、
自定义扫码引导文案与浏览器直达链接）。客户端不解析二维码 URL 中的服务特定参数。

登录会话与当前浏览音源相互独立。选择本地音乐不会调用 `logout`，切换平台也不会清空
其他平台的会话或正在播放的队列。`logout` 只清除当前 `args.platform` 的凭据；
多平台插件必须按平台分别存储凭据，不能使用一个全局 Cookie 覆盖所有账号。
每首歌曲的播放、收藏与上报会继续路由给它所属的平台。

歌单返回 `id`、`name`、`description`、`coverUrl`、`songCount`、`owner`（账号 ID）、
`writable` 和 `isFavorites`。当前账号自己的喜欢歌单应设置 `isFavorites=true`，并
保留服务返回的名称，例如 `<用户名>喜欢的音乐`。客户端会将它作为唯一的喜欢歌单，
不再额外生成一份同内容的歌单。分页必须正确处理 `limit` 和 `offset`，只返回当前页；
歌单列表和完整歌曲列表由客户端按平台、连接及账号缓存，插件不需要另写一套歌单缓存。

宿主提供的 `host` 接口如下：

| 接口 | 用途 |
| --- | --- |
| `host.http({url, method, headers, body})` / `host.http_json(spec)` | 访问清单声明的 HTTPS 域名；后者直接解析 JSON 响应 |
| `host.socket({operation, id, host, port, data, timeoutMs})` | 原生客户端建立 TCP 连接；需要声明主机并由用户授予连接权限 |
| `host.socket_server({operation, id, host, port, clientId, data, timeoutMs})` | 原生客户端监听 TCP 端口；需要声明地址并由用户授予服务端权限 |
| `host.websocket({operation, id, url, data, timeoutMs})` | 打开、发送、接收或关闭 WebSocket；需要用户授予 WebSocket 连接权限 |
| `host.websocket_server({operation, id, host, port, path, clientId, data, timeoutMs})` | 原生客户端监听 WebSocket 服务；需要声明监听地址并由用户独立授予服务端权限 |
| `host.crypto({operation=..., ...})` | `md5`、`sha1`、`sha256`、`hmac`、`base64`、`base64_decode`、`xor`、`zlib_inflate`、`zlib_deflate`、`krc_decode`、`aes`、`rsa_modpow` |
| `host.drm({operation=..., ...})` | 二进制块解密：`aes_block`、`aes_samples`、`cenc_sample`、`rsa_decrypt`、`aes_cmac`、`constant_time_equals` |
| `host.json_encode(value)` / `host.json_decode(text)` | JSON 编解码 |
| `host.url_encode(text)` / `host.url_decode(text)` | URL 百分号编码与解码 |
| `host.cookie_compact(text)` / `host.cookie_field(text, name)` | 规范化通用 Cookie Header、读取字段 |
| `host.cookie_merge(previous, setCookieHeaders)` | 合并响应 Cookie，保留没有被覆盖的凭据字段 |
| `host.random_hex(count)` / `host.now()` | 随机数和 Unix 毫秒时间 |
| `host.timer({id,intervalMs})` | 注册 `call("timer",{id})` 周期回调；100–60000 毫秒、每插件最多 4 个 |
| `host.storage_get(key)` / `host.storage_set(key, value)` | 清单申请存储权限时使用；总量最多 1 MB |
| `host.storage_keys()` / `host.storage_clear()` | 枚举或清空插件自己的持久化空间 |
| `host.file({operation, path, data, encoding, recursive})` / `host.files(spec)` | 申请文件管理权限后访问插件专属文件沙箱；支持 `read`、`write`、`append`、`list`、`mkdir`、`stat`、`exists`、`delete` |
| `host.info()` / `host.plugin_info()` | 读取插件清单、宿主运行端和可用 host 特性 |
| `host.resource(path)` / `host.read_resource(path)` / `host.resource_keys()` | 读取或枚举 ZIP 中的 JSON、TXT、Markdown、HTML、CSS、JS、SVG 文本资源；不能访问宿主文件系统 |
| `host.log(level, message, data)` | 写入经过脱敏和长度限制的宿主诊断日志 |
| `host.sleep(milliseconds)` | 在 Lua 异步挂起一小段时间，最长 60 秒；适合轮询和限流 |
| `host.add_setting(spec)` | 向设置页注册一个受宿主约束的设置项；返回当前值 |
| `host.add_page(spec)` | 向设置页注册一个由 Flutter 宿主渲染的插件页面；返回 `true` |
| `host.page(id)` / `host.pages()` | 读取本插件已注册页面的当前描述或概要列表 |
| `host.pages.list()` | 列出公共内置页的字符串 ID |
| `host.pages.page_push(id)` / `host.pages.page_pop()` | 在主窗口打开或退出公共页，插件需声明 `permissions.navigation` |
| `host.update_page(spec)` / `host.set_page_elements(spec)` | 改写页面标题与布局，或整体替换控件列表；返回编辑后的页面 |
| `host.add_page_element(spec)` / `host.update_page_element(spec)` | 新建控件（可用 `at`、`before`、`after` 定位）或局部改写控件属性 |
| `host.remove_page_element(spec)` / `host.move_page_element(spec)` | 删除控件或调整控件顺序 |
| `host.add_player_menu_item(spec)` | 向正在播放页右上角的“三个点”菜单注册一个项目；返回 `true` |
| `host.player_control(spec)` | 控制播放器播放、暂停、上下首、进度跳转或调节音量；返回执行结果 |
| `host.player_state()` / `host.player_status()` / `host.player_queue()` / `host.player_track()` / `host.now_playing()` | 查询播放状态、队列或当前歌曲；`host.now_playing()` 是 `host.player_track()` 的别名，没有当前歌曲时返回 `nil` |
| `host.player_lyrics()` / `host.player_recent()` | 查询当前歌词和最近播放歌曲；最近播放需要 `history` 隐私权限 |
| `host.colors()` / `host.set_colors({mode, accent})` | 读取或设置全局强调色，返回 `{ok=true, mode=..., accent="#RRGGBB"}`；需要清单声明 `permissions.appearance`，`mode` 取 `fixed`、`nowPlaying`、`custom`，`accent` 形如 `#RRGGBB` |
| `host.permissions()` / `host.request_permission(scope)` | 查看本插件声明/已获准的数据权限，或主动请求一个权限；未声明的权限返回 `false` |
| `host.library(spec)` / `host.search(spec)` | 在 `library` 权限下读取歌单、指定歌单/专辑曲目、本地音乐、搜索及按目录 ID 播放 |
| `host.native(spec)` | 受限原生宿主能力：支持表、音频诊断、设备摘要和桌面歌词设置，见下节 |
| `host.user(spec)` | 在 `profile` / `history` 权限下读取平台与账号基本资料或本机收听统计 |

### 受限原生宿主能力

`host.info().features` 中的 `native_host_v1` 表示宿主实现以下协议。它不表示当前
平台具备所有能力。`host.native()` 等价于 `{operation="capabilities"}`，无需权限，
返回 `{ok=true, supported=true, version=1, platform="windows", operations={...},
desktopLyrics=true}`。`operations` 的键是下表中的操作，各值包含 `supported` 和
所需 `permission`。支持状态可能随引擎改变，每次使用前应重新查询。

| operation | permission | 结果 `data` |
| --- | --- | --- |
| `audio.status` | `native_audio` | `engine="lazer-audio"`、`streamOpen`、`source`、`output`、`metrics` |
| `audio.devices` | `native_audio` | `snapshot="cached-catalog"`、`busy`、`total`、`truncated`、`items` |
| `lyrics.status` | `native_control` | `scope="requested-settings"`、`mode`、`locked`、`lines`、`desktopSupported` |
| `lyrics.configure` | `native_control` | 校验、应用后返回同 `lyrics.status`；只允许 `mode`、`locked`、`lines` |

成功返回 `{ok=true, supported=true, data={...}}`。无原生引擎、无设备目录、浏览器
或平台不支持时返回 `{ok=false, supported=false, error={code="..."}}`，不会伪造
成功或自动启动原生引擎。未知操作也是 `unsupported_operation`。参数错误返回
`invalid_argument`，原生快照读取失败返回 `snapshot_unavailable`，不会返回内部异常、
动态库路径或设备 token。未声明、拒绝、撤销权限或插件失效仍抛出 Lua 错误，使用 `pcall`
处理；`host.player_control({command="native_audio.status"})` 等原始入口受相同权限约束。

`source` 包含 `codec`、`sampleRate`、`channels`、`bitsPerSample`、`formatKind`、
`dsdRateMultiplier`、`lossless`。`output` 包含 `initialized`、同名格式字段、
`containerBitsPerSample`、`isFloat`、`exclusive`、`dspActive`、`formatMatchesSource`、
`bitPerfect`、`agreesWithEngine`。`bitPerfect` 从已初始化、独占、无 DSP、格式一致四个
条件推导。`output.scope="engine-negotiated-not-dac-readback"`：结果不是 DAC 物理锁定
读回，也不承诺系统混音器以外的行为。未打开流时 `source`/`output` 可为 `nil`。
`metrics` 可为 `nil`，否则含 `ringFillFrames`、`ringCapacityFrames`、
`ringLowWatermarkFrames`、`ringHighWatermarkFrames`、`underrunActive`、`underrunFrames`。

设备结果只读取宿主现有目录，不扫描、不申请 USB 权限、不打开设备、不探测格式。
最多返回 64 项，每项仅含临时 `index`、最多 256 字符的 `name`、`isDefault`、
`isActive`、`isSelected`。`total` 与 `truncated` 明示截断；这些索引不可作为设备
控制句柄。没有 FD、USB 路径、稳定硬件身份、流 URL、曲目路径或动态库路径。

歌词 `mode` 只能是 `off` / `floating` / `desktop`，`locked` 必须为布尔值，
`lines` 必须为 1–5 的整数，至少提供一项；其他参数均拒绝。完整校验通过后才修改。
浮动歌词仅桌面平台支持，桌面附着仅 Windows 支持。状态是用户请求的设置，不是窗口
已成功创建/附着的健康证明。所有改动只调用宿主已有设置入口，互斥与持久化规则与 UI
一致；不开放窗口句柄、原生 method channel、任意 FFI、进程命令或文件操作。

配置队列固定为一个执行项加一个等待项。新配置只替换尚未执行的等待项，旧等待项返回
`{ok=false, supported=true, error={code="superseded"}}`；活动项的持久化不会提前完成。
多字段修改按 `mode` → `locked` → `lines` 执行，每次等待之后重新验证权限与插件
生命周期。撤销/停用不会回滚先前已授权的修改，但会阻止其余修改；重新授权不会复活旧调用。
关闭宿主会释放等待项并阻止活动项的后续修改。不创建计时器、事件订阅、轮询任务或插件缓存。

```lua
local supported = host.native()
if supported.operations["audio.status"].supported then
  local success, result = pcall(host.native, {operation="audio.status"})
  if success and result.ok then
    -- Render result.data; do not treat the negotiated format as a DAC readback.
  end
end
-- Invoke from a user action, not the plugin's installation/describe phase:
local success, result = pcall(host.native, {
  operation="lyrics.configure", mode="floating", locked=false, lines=3
})
```

这些原生操作按需调用即可，不必注册轮询计时器；权限在首次用户操作时申请。
独立前端若把这些操作转发给外部连接，仍须在自身桥接层验证调用者身份，
并使用受限操作白名单。

### 独立前端与隐私资料

独立前端插件可以组合宿主页面编辑 API、主题/布局描述、播放事件与后端资料 API，
也可以通过已授权的 TCP / WebSocket 服务连接自己实现的外部前端。ZIP 现在允许随包携带
HTML、CSS、JavaScript 与 SVG，使用 `host.resource("frontend/index.html")` 读取。
它们是受包大小与路径限制的只读文本资源，宿主不会执行 JavaScript，也不会赋予宿主文件系统访问能力。
Flutter 内的页面仍由宿主渲染；本版本没有任意 Widget 注入或替换整个应用进程的接口。

隐私权限必须在 `permissions.data` 中声明，并在实际读取前由用户同意。各项权限互相独立：

| scope | 可读取的内容 |
| --- | --- |
| `library` | 当前资料库歌单、指定歌单/专辑曲目、本地音乐条目、音乐搜索；按宿主目录 ID 开始播放 |
| `profile` | 已连接平台与能力、当前平台、账号原始 ID、昵称、头像 |
| `history` | 最近播放，以及本机记录的播放次数、跳过次数和收听时长 |
| `native_audio` | 原生音频格式、实际输出路径条件、缓冲/欠载指标和设备名称摘要 |
| `native_control` | 桌面/悬浮歌词的启用、锁定、显示行数；包括读取这些设置 |

声明并不等于授权。插件可先调用 `host.request_permission("library")`，用户拒绝时返回
`false`；直接调用受保护的数据 API 时也会先触发授权申请，拒绝则抛出 Lua 错误，可用 `pcall` 处理。
未声明的数据权限不会弹窗，也不会触达后端。`host.permissions()` 返回
`{declared={...}, granted={...}}`。授权按插件存储，用户可在插件详情里逐项撤销，
撤销无需重启插件，正在加载但尚未返回 Lua 的私密数据也会被丢弃。插件更新会重新申请权限。
旧 `host.player_recent()` 和 `player_control` 的 `recent` / `recent_tracks` / `recenttracks`
别名同样需要 `history`，旧插件需要补充声明。

```lua
-- 不要在插件入口初始化中申请资料：安装探测阶段没有宿主资料接口。
-- 在用户点击页面按钮、播放器菜单或外部前端发来明确请求之后调用：
if not host.request_permission("library") then
  return {error = "library permission declined"}
end
local lists = host.library({operation="playlists", offset=0, limit=50})
local tracks = host.library({operation="tracks", id=lists.items[1].id,
  offset=0, limit=100})
host.library({operation="play", kind="playlist", id=lists.items[1].id,
  index=0})
local search = host.search({query="Miku", offset=0, limit=30})
local info = host.user({operation="profile"}) -- 单独申请 profile
local stats = host.user({operation="statistics", range="last7Days"}) -- history
```

`host.library` 的 `operation`：

- `playlists`：当前平台的个人歌单；本地离线平台返回空列表。
- `tracks`：`id` 指定的歌单曲目；`album`：`id` 指定的专辑曲目。
- `local`：本地音乐库中可播放的条目，不包含文件路径。
- `search`：`query` 为 1–256 字符，返回 `tracks`、`albums`、`artists`、`playlists` 四个分页结果。
- `play`：`kind` 为 `song` / `album` / `playlist`（默认）；`id` 使用前述查询返回的
  完整宿主 ID，`index` 为从零开始的起播位置。此操作只接受目录身份，不接受任意 URL 或文件路径。

分页结果为 `{items, offset, limit, total, hasMore}`；`offset` 从零开始，`limit` 默认 50，
限制为 1–200。宿主复用目录缓存，然后切出响应分页；大型远端歌单的首次加载仍取决于平台后端。
歌单返回 `{id,name,description,coverUrl,trackCount}`，歌曲保持播放器 `track` 的通用结构。
本地文件封面不会导出绝对路径；只返回无 URL 用户名/密码的 HTTP(S) 封面地址。

`host.user` 的 `operation`：

- `profile`（默认）：返回 `{activePlatform,activeConnection,accounts}`；每个账号只含
  `{connection,platform,id,name,handle,avatarUrl}`，`id` 保留平台的原始字符串身份。
- `platforms`：返回平台 `{id,name,connection,active,signedIn,capabilities}` 列表。
- `statistics`：`range` 可为 `today` / `last7Days` / `last30Days` / `allTime`（默认），
  返回 `{source="device",range,playCount,skipCount,durationMs,mostPlayed,mostSkipped}`。
  两个歌曲排行采用相同分页结构，条目为 `{track,playCount,skipCount,durationMs}`。
  这些是本机记录，不冒充平台账号的跨设备历史总量。

账号 Cookie、密码、令牌、认证详情、插件私有存储、可播放音源 URL 及本地文件路径均不通过这些接口导出。
外部前端应对客户端连接进行认证，只转发它真正需要的响应；网络/监听权限仍按原有清单单独申请。
同一个 Lua VM 不能在正在执行的操作中等待宿主再次调用自身目录后端；这类重入会立即失败。
音乐平台插件自己的前端应直接调用其 Lua 目录函数，独立前端插件可以调用其他平台后端。

插件可以在入口文件执行时注册设置、插件页面和正在播放菜单项目。注册是幂等的，同一个插件内重复使用
相同的 `id` 会更新项目。设置值由宿主持久化，插件通过 `setting_changed` 操作接收变化；
页面控件变化通过 `page_event` 操作接收，菜单项目点击后通过 `player_menu` 操作接收当前歌曲的通用
`track` 对象。页面布局和控件始终由 Flutter 宿主创建，Lua 只提供数据描述，不能传入 Widget 或执行
Flutter 代码。
订阅 `player_event` 要在 `manifest.json` 的 `capabilities` 中写 `player_events`（或 `player-events`）。只写在 `describe` 里不会订阅。激活的订阅者会收到曲目、队列、歌词和播放状态变化。

```lua
-- 播放控制示例：
host.player_control({ command = "play" })
host.player_control({ command = "seek", positionMs = 30000 })
host.player_control({ command = "volume", volume = 0.8 })
local state = host.player_state()
local queue = host.player_control({ command = "queue" })
if queue.length > 0 and queue.currentIndex < queue.length - 1 then
  host.player_control({ command = "play_index", index = queue.currentIndex + 1 })
end
host.player_control({ command = "repeat", mode = "all" })
host.player_control({ command = "shuffle", enabled = true })
local lyrics = host.player_lyrics()
local recent = host.player_recent()

-- 接收宿主广播的播放事件：
-- operation == "player_event", args.type 为 "track" | "queue" | "lyric" | "status"
```

```lua
local quality = host.add_setting({
  id = "quality",
  type = "select", -- toggle / select / text / number / action
  title = "音质",
  subtitle = "选择播放音质",
  default = "standard",
  options = {
    {value = "standard", label = "标准"},
    {value = "high", label = "高"},
  },
})

host.add_player_menu_item({
  id = "copy_id",
  label = "复制歌曲 ID",
  icon = "content_copy",
})

host.add_page({
  id = "tools",
  title = "工具",
  subtitle = "插件工具页",
  icon = "settings",
  elements = {
    {type = "section", title = "常用操作"},
    {type = "text", text = "这是由宿主渲染的说明文字。"},
    {type = "toggle", id = "enabled", title = "启用功能", value = true},
    {type = "select", id = "mode", title = "模式", value = "a",
      options = {{value = "a", label = "模式 A"}, {value = "b", label = "模式 B"}}},
    {type = "slider", id = "volume", title = "强度", min = 0, max = 100, step = 5, value = 50},
    {type = "text_field", id = "query", title = "关键词", placeholder = "输入关键词"},
    {type = "button", id = "refresh", title = "刷新", icon = "refresh"},
  },
})

return {
  call = function(operation, args)
    if operation == "setting_changed" then
      -- args.id 和 args.value 是宿主保存后的值；action 的 value 为 nil
      return true
    end
    if operation == "player_menu" then
      -- args.id 是项目 ID，args.track 是当前播放歌曲的通用模型
      return true
    end
    if operation == "page_event" then
      -- args.page、args.id 和 args.value 是宿主发回的控件事件
      return true
    end
    -- 其余平台操作……
  end
}
```

### 打开公共页面

`host.pages.list()` 返回 `{"oobe", "settings", "plugins", "now_playing"}`。四项分别对应使用引导、设置、插件管理和正在播放页。插件可以随时枚举或读取这些常量。`host.info().features` 含 `page_navigation` 的宿主支持导航。

在插件清单中加入 `"permissions": {"navigation": true}`，即可在用户点击插件菜单或控件时打开页面。宿主检查每次调用的页名和权限，检查失败时可用 `pcall` 读取错误。

```lua
host.pages.page_push(host.pages.oobe)
host.pages.page_push(host.pages.settings)
host.pages.page_pop()
```

`page_push` 在主窗口受理请求后返回 `true`，插件可继续执行。栈顶已经是同一个由此接口打开的页面时，再次调用也返回 `true`。`page_pop` 退出位于栈顶的公共页，已返回根页或栈顶是其它路由时返回 `false`。主窗口尚未就绪或有模态弹窗挡在上方时，导航请求返回 `false`。重新打开使用引导可查看引导内容，原有的引导完成记录保留。`host.pages()` 继续列出当前插件注册的自定义页面。

### 开发者控制台

在已启用的控制台中按 Enter 运行一行 Lua，Shift+Enter 换行，上下方向键浏览历史。表达式直接显示返回值，也支持以 `=` 或 `return` 开头。每个 `host` 成员同时按原名导入，例如 `pages`、`player_state` 和 `json_decode`。独立控制台窗口也使用主窗口的同一会话。

```lua
1 + 2
pages.list()
pages.page_push(pages.oobe)
player_state().state
x = 40
x + 2
```

可以在一行内用分号连接多条语句，并用 `return` 返回最后的结果。全局变量保留到 `/reset`、关闭控制台功能或 VM 因运行限额重建。`/clear` 只清空输出，`/help` 列出播放控制、日志等命令。控制台声明了页面导航权限，网络、持久化存储、文件、外观和私人资料沿用宿主的权限检查。注册设置项、菜单或自定义页面需要已安装插件的宿主回调。

### 页面编辑

`host.add_page(spec)` 负责首次注册；页面注册之后，Lua 仍可以在运行时改写页面布局、
修改已有控件或新增控件。所有编辑都提交纯数据，由宿主校验后写入 Flutter，并且只作用于
该插件自己注册的页面。

| 接口 | 用途 |
| --- | --- |
| `host.page(id)` | 读取页面当前描述：`{id,title,subtitle,icon,layout,elements}` |
| `host.pages()` | 列出本插件页面概要：`{id,title,subtitle,icon,elements,layout}`，`elements` 为控件数量 |
| `host.update_page({page,...})` | 改写标题、副标题、图标与布局；省略 `page` 时可用 `id` |
| `host.set_page_elements({page,elements})` | 整体替换控件列表；`elements={}` 清空页面 |
| `host.add_page_element({page,...})` | 新建控件；`at`（从 1 起）、`before`、`after` 决定插入位置，缺省追加 |
| `host.update_page_element({page,...})` | 按 `element`（或 `id`、`index`）局部改写控件；未提交的字段保持原样 |
| `host.remove_page_element({page,element})` | 删除控件 |
| `host.move_page_element({page,element,to})` | 调整顺序；`to` 为目标位置（从 1 起），也可直接给目标控件 ID |

```lua
-- 页面布局：控件之间的间隙、页面内边距、宽度上限、对齐与排布方式
host.update_page({
  page = "tools",
  title = "工具箱",
  gap = 18,            -- 相邻控件之间的间隙
  inset = 14,          -- 页面左右内边距
  maxWidth = 720,      -- 内容宽度上限，0 表示跟随应用布局
  align = "center",    -- start / center / end / stretch
  direction = "grid",  -- vertical / horizontal / grid
  columns = 2,         -- grid 列数 1–4
  card = true,         -- 是否保留分组卡片外观
  header = true,       -- 是否保留标题与副标题
})

host.add_page_element({
  page = "tools",
  before = "refresh",
  type = "toggle",
  id = "auto_sync",
  title = "自动同步",
  value = true,
  gap = 6,     -- 该控件之前的额外间隙
  padding = 4, -- 该控件左右的内缩
})

host.update_page_element({page = "tools", id = "auto_sync", title = "自动同步收藏"})
host.move_page_element({page = "tools", element = "auto_sync", to = 1})
host.remove_page_element({page = "tools", element = "auto_sync"})

-- 读取宿主侧的真实状态，再决定下一次编辑
local page = host.page("tools")
local count = #page.elements
```

`add_page` 与 `update_page` 都接受平铺的布局键（`gap`、`inset`、`maxWidth`、`align`、
`direction`、`columns`、`card`、`header`），也可以写成嵌套的 `layout = {...}`。数值会被
限制在宿主允许的范围：`gap`、控件 `gap` 与 `padding` 为 0–96，`inset` 为 0–96，
`maxWidth` 为 0–2400，`columns` 为 1–4；无法识别的 `align`、`direction` 或控件字段会
直接报错，不会被静默忽略。

页面和控件的 `id` 只能使用 `[a-zA-Z0-9_.-]`，长度为 1–64。每个插件最多 16 个页面、
每页最多 128 个控件，同一页内的控件 ID 不能重复：重复的新增或改名会被拒绝。
`host.update_page_element` 只覆盖传入的字段，用户已经选择的开关与滑块值不会因为一次
文案修改而丢失。

### 文件沙箱

清单声明 `permissions.filesystem=true` 后，宿主会在第一次调用文件接口时申请“文件管理”权限。
文件接口只接受相对路径，根目录是插件自己的 `lua_plugin_data/<plugin-id>/files`，不能访问
插件目录、应用目录或其他插件的数据。文本默认使用 UTF-8；`encoding="binary"` 返回或写入
字节数组，`encoding="base64"` 用 Base64 字符串传递二进制内容。

```lua
local spec = {operation="write", path="cache/state.json",
  data=host.json_encode({version=1})}
host.file(spec)
local state = host.json_decode(host.file({operation="read", path="cache/state.json"}))
for _, entry in ipairs(host.file({operation="list", path="cache"})) do
  host.log("debug", entry.path, entry)
end
```

`delete` 默认只删除空目录；传入 `recursive=true` 才会删除目录及其内容。文件沙箱单个文件
最多 4 MB、总量最多 16 MB，目录项最多 2048 个。浏览器运行时使用同源的持久化沙箱，接口
和权限语义与原生运行时一致。

设置规格必须包含 `id` 和 `title`（也可用 `label`）。`select` 需要非空 `options`，
每项包含字符串 `value` 和 `label`；`number` 可提供 `min`、`max`、`step`；`text` 最多
保存 2048 个字符；`action` 是一个按钮，不保存值。设置和菜单项目均有数量、长度和类型
限制，越界或无效规格会被拒绝。页面最多 16 个，每页最多 128 个元素；元素类型包括
`text`、`section`、`divider`、`spacer`、`button`、`toggle`、`select`、`slider` 和
`text_field`，交互元素必须提供唯一 `id`。`icon` 使用有限的 Material 图标名称，未知名称
显示扩展图标。插件页面和菜单项目只会在插件启用且运行成功时出现。

`text_field` 的 `value` 上限是 **16384 字符**（`kMaxPluginPageTextFieldChars`）。
注意这是**硬拒绝**而不是截断：声明页面、替换元素或运行时更新控件时一旦超限，
操作都会失败；页面初始声明超限时整张页面注册失败，插件随之启动失败，它的主题也不会
被应用。要展示长文本（例如令牌 JSON）时，插件自己先截断并给出获取完整内容的地址。

`host.http` 是异步函数，插件调用时可以直接使用返回值；嵌套函数、循环和 `pcall` 均支持等待 HTTP。
返回 `{status,headers,body}`，其中 body 是字符串，多个 Set-Cookie 用换行分隔。
`host.crypto` 的 RSA 运算支持 `inputEncoding="utf8"` 和 `reverse=true`，用于原始 RSA
模幂输入；默认输入为十六进制字符串。AES 支持 CBC/ECB 和 PKCS7 填充。

### 二进制块解密 `host.drm`

`host.crypto` 是按文本设计的：密钥是 UTF-8 字符串、载荷是 base64 或十六进制、AES 一律套
PKCS7。这对请求签名够用，对媒体数据不行——内容密钥是 16 字节裸数据，载荷是文件里的字节区间，
而且**绝不能套 PKCS7**：数据本身已经按块对齐，补或去填充会让后面每个样本都错位。

`host.drm` 因此直接按字节工作，不填充、不带编码假设：

| 操作 | 说明 |
| --- | --- |
| `aes_block` | `{key, mode="ecb"\|"cbc"\|"ctr", iv, data, encoding}` 单次块解密 |
| `aes_samples` | `{key, mode, iv, samples=[...], encoding}` 同一密钥批量解密，复用密钥编排 |
| `cenc_sample` | `{key, iv, data, subsamples=[[clear,encrypted],...]}` 解密一个 CENC 样本 |
| `rsa_decrypt` | `{data, modulus, privateExponent, scheme="raw"\|"pkcs1"}` 原始模幂解密 |
| `aes_cmac` | `{key, data}` 计算 AES-CMAC |
| `constant_time_equals` | `{a, b}` 定长时间比较，用于许可证标签 |

几个必须知道的行为：

- **CBC/ECB 要求输入是块大小的整数倍**，否则返回错误而不是悄悄丢掉尾巴。
- **CTR 接受任意长度**，这是 CENC 用它处理尾部不完整块的原因。
- **`cenc_sample` 的 `subsamples` 是关键**：CENC 不加密整个样本，而是「N 字节明文、M 字节
  密文」交替。省略 `subsamples` 时按整块处理。密文长度不是 16 的倍数时，尾部自动走 CTR，
  这是 CENC 规范的要求。
- **错误以 `{error="..."}` 返回，不抛异常**。宿主里抛出的 Dart 异常会直接拖垮整个 VM，
  而不是变成可捕获的 Lua 错误；返回错误对象可以让插件自行降级。
- 单次调用上限 8 MB。处理大文件请按样本切片，不要一次塞整个文件。

```lua
-- 解一个样本：16 字节明文 + 32 字节密文 + 16 字节明文
local answer = host.drm({
  operation = "cenc_sample",
  key = "hex:2b7e151628aed2a6abf7158809cf4f3c",
  iv = "hex:000102030405060708090a0b0c0d0e0f",
  data = sample_bytes,            -- base64
  subsamples = { { 16, 32 } },
})
if answer.error ~= nil then
  host.log("warn", "decrypt failed", { reason = answer.error })
  return { error = { code = 70 } }
end
local plain = answer.data           -- base64
```

载荷默认按 base64 解析。十六进制请写 `hex:` 前缀——不加前缀且长度不足 32 个字符的纯十六进制串
会被当成 base64，因为全零缓冲区编码出来（`AAAA…`）本来也长得像十六进制，靠猜会截半。
所有插件调用在自己的 Lua VM 中串行执行，并有时间上限；异常、超时和重启不会让插件访问 Dart 对象、Flutter Widget、文件路径、进程、动态库或其他插件。

`host.info()` 返回的数据只描述当前插件和宿主能力，不包含账号 Cookie、令牌、签名 URL 或其他插件的数据。资源路径必须是安全的相对路径；资源在安装时从 ZIP 读入内存，插件不能通过它访问宿主目录。`host.log` 的消息会经过宿主脱敏，插件不应把凭据放进日志。

音乐平台插件应返回客户端模型需要的字段：歌曲使用 `id`、`title`、`artists`、`albumId`、`albumName`、`coverUrl`、`durationMs`；音频流使用 `url`、`contentType`、`suffix`、`bitRate`、`size`；歌词使用 `lines`（每行包含 `text` 和可选 `startMs`）、`lrc`、`translation`、`wordByWord` 和 `offsetMs`。`id` 只在插件内部使用，客户端会将 provider、连接和实体类型编码进 `MusicId`。

导入流程会先验证路径、大小、清单和 Lua 入口，再在临时目录启动 VM。启动成功后才替换旧版本；失败会保留旧版本。停用、更新或卸载前客户端会停止该插件的请求和关联播放会话。插件不应把 Cookie、令牌或签名音频 URL 写入日志、返回错误文本或长期缓存；会话凭据只能放在 `host.storage_*` 中。

网易云 Gateway 的完整示例位于 `E:\projects\lazer_ncm\netease-cloud`。本地开发时可自行打包后导入；插件 ZIP 只用于本地验证，暂不随客户端仓库或插件市场上传。Navidrome 暂不随插件包提供实现。

## 扩展的平台接口

客户端没有内置流媒体网关。API 路径、签名、响应解析、账号规则和平台文案均应由 Lua 提供。
新增能力均为可选；只有实现后才在 `capabilities` 中声明。

| 能力 | 操作和返回值 |
| --- | --- |
| `homeFeed` | `homeFeed` 返回 `{featured,featuredSongs,quick,daily,recommended,playlists,albums,editorialPlaylists}`；歌曲、专辑和歌单均使用通用模型 |
| `savedAlbums` | `savedAlbums({limit,offset})` 返回收藏的专辑当前页 |
| `radio` | `radio({kind,seed,playlist,limit})`；kind 为 `personal`、`heart` 或 `artist`，返回歌曲数组 |
| `charts` | `charts` 返回排行榜的歌单模型，歌曲通过 `playlistSongs` 分页取得 |
| `comments` | `comments({id,limit,offset})` 返回 `{hot,latest,total,hasMore}`；`setCommentLiked({id,commentId,liked})` 设置点赞 |
| `listenTogether` | `listenTogether({operation,...})` 支持 `create/createMulti/join/status/leave/heartbeat/command`，以及可选的 `syncPlaylist/syncList`；返回 `{roomId,inviterId,members}` |

### 主题与页面布局

客户端的通用 UI 已经通过内置主题和布局定义集中提供。当前默认主题是
`builtin.apple`，默认布局是 `builtin.adaptive`，电视使用 `builtin.television`。
卡片圆角、列表行高度、页面标题字号、玻璃模糊强度、页面边距和内容最大宽度等值由
声明式令牌控制；页面仍由宿主负责创建 Widget、焦点、语义树和平台交互。

Lua 皮肤复用同一组 JSON 形状的令牌，而不是返回 Flutter Widget 或执行任意 UI
代码。皮肤可以覆盖主题令牌和布局令牌，未知字段会被忽略，越界数值会回退到宿主允许的
范围。这样同一套页面可以换皮，插件也不能绕过宿主的权限、无障碍和输入安全边界。

插件可以在 `describe` 顶层声明 `theme=true`，客户端随后调用 `theme` 操作；也可以直接
把令牌放在 `theme` 字段中。操作返回值示例：

```lua
if operation == "theme" then
  return {
    theme = {
      id = "example.dark",
      name = "Example Dark",
      elements = {
        pageTitleCompactSize = 36,
        groupedCardRadius = 18,
        displayWeight = 800,
        titleWeight = 700,
        bodyWeight = 400,
        labelWeight = 600,
        lyricWeight = 500,
        lyricTranslationWeight = 400,
        lyricLineHeight = 1.55,
        lyricTranslationGap = 6,
        lyricSpringStiffnessScale = 1.1,
        lyricSpringDampingScale = 0.95,
        lyricStaggerDelay = 0.04,
        lyricFocusScaleDelta = 4,
      }
    },
    layout = {
      id = "example.compact",
      name = "Example Compact",
      compactInset = 18,
      regularInset = 28,
      maxContentWidth = 1080,
    }
  }
end
```

`displayWeight`、`headingWeight`、`titleWeight`、`bodyWeight` 和 `labelWeight` 会覆盖
对应的 Material 文本层级；宿主会把数值限制在 100–900 并映射到 Flutter 可用字重。
主题操作失败只会忽略皮肤，不会让音乐平台启动失败。

**字重/字体是「默认值」，用户的选择优先。** 字体自定义（`设置 → 界面与布局 → 字体自定义`）
里的字体族、每个分类的字号缩放与字重、以及歌词字重，一旦用户动过，就压过皮肤令牌：

| 用户设置 | 皮肤对应令牌 | 谁生效 |
| --- | --- | --- |
| 字体族（MiSans / 系统 / 导入字体） | 无（皮肤不能指定字体族） | 永远是用户 |
| 某分类的字重 | `displayWeight` / `titleWeight` / `bodyWeight` / `labelWeight` | 用户设过就用户，没设过才用皮肤 |
| 某分类的字号缩放 | 无 | 永远是用户 |
| 歌词字重 | `lyricWeight`（页面主歌词） | 用户拖过滑块就用户，否则皮肤 |

皮肤作者照常写 `titleWeight = 600` 这类令牌即可，它表达的是「这一版默认多粗」；
用户改过之后宿主不会再用它去覆盖。实现落点：`lib/theme/font_preferences.dart` 的
`FontPreferences.applyTo` / `weightFor`，`lib/widgets/apple_ui.dart` 的各处标题
（都走 `context.fonts.apply(category, …)`），`lib/lyrics/line_content.dart` 的
`honorThemeWeight`，以及 `AppState.lyricWeightForSkin()`。

#### 颜色令牌（`elements.colors` / `elements.darkColors`）

皮肤可以覆盖宿主的语义颜色，宿主仍然掌管对比度、焦点、语义树与全部 Widget。
槽位名与内置 Apple 调色板一致；`darkColors` 缺省时沿用 `colors`（只做浅色的皮肤
不用写两遍）。

| 槽位 | 用途 | 浅色默认（Apple） |
| --- | --- | --- |
| `background` | 页面画布 | 系统分组背景 |
| `secondaryBackground` | 画布上浮一层 | |
| `tertiaryBackground` | 第三层容器 | |
| `groupedBackground` | 分组列表底 | |
| `secondaryGroupedBackground` | 卡片 / 分组行 | |
| `tertiaryGroupedBackground` | 卡片内嵌层 | |
| `label` | 主文字、图标 | 近黑 |
| `secondaryLabel` / `tertiaryLabel` / `quaternaryLabel` | 逐级弱化文字 | |
| `fill` / `secondaryFill` / `tertiaryFill` | 控件填充与 hover | |
| `separator` / `opaqueSeparator` | 发丝线 / 实心分隔 | |
| `accent` / `accentSoft` | 强调色与它的柔化底 | 系统蓝 |
| `glass` / `glassStrong` | 玻璃面板 / 播放条底色 | |

取值格式：`#rgb`、`#rrggbb`、`#aarrggbb`、`0xAARRGGBB` 或整数 ARGB；无法解析的值
与未知槽位会被忽略。除槽位名外还接受一组别名（大小写不敏感），方便纸感/手帐类
皮肤用自己的词汇：`canvas`/`page`/`ivory`/`ivoryMedium` → `background`，
`surface`/`card`/`ivoryLight`/`panel` → `secondaryGroupedBackground`，
`ink`/`text`/`slateDark` → `label`，`muted`/`cloudDark` → `secondaryLabel`，
`dim`/`cloudMedium` → `tertiaryLabel`，`hairline`/`stone` → `separator`，
`highlight`/`oatWarm` → `fill`，`clay` → `accent`，
`playerBar`/`playerSurface`/`glassStrong` → `glassStrong`。

只给 `label` 与 `background` 时，宿主会用 ink 的透明度派生 `fill`/`separator`，
并用画布色派生 `glass`/`glassStrong`，所以五个颜色也能得到一个自洽的皮肤。

#### 组件几何令牌

| 令牌 | 默认 | 范围 | 作用 |
| --- | --- | --- | --- |
| `railWidth` | 0（自适应 216–264） | 0–420 | 桌面侧栏宽度；`0` 跟随窗口比例 |
| `playerBarHeight` | 0（92） | 0–200 | 桌面播放条最小高度 |
| `compactPlayerBarHeight` | 0（56/60） | 0–160 | 紧凑播放条最小高度 |
| `cornerScale` | 1 | 0–2 | 全局圆角系数：每个 `BorderRadius` 都乘上它，`0` = 全直角，`2` = 加倍。用户在设置里选了「自行调节」时以用户值为准 |
| `glassBlurSigma` | 16 | 0–48 | 玻璃模糊强度；`0` 即完全不模糊（纸面皮肤必设） |
| `pageTitleWeight` | -1 | 100–900 | 页面大标题的字重；`-1` 用 `displayFontWeight` |
| `pageTitleSubtitleGap` | -1 | -1–96 | 大标题与副标题之间的空隙（px）；`-1` 用 5 px |
| `playerBarArtistSize` | -1 | -1–48 | 播放条左侧歌手行的字号（px）；曲名与译文不受影响 |
| `playerBarArtistWeight` | -1 | -1–900 | 播放条左侧歌手行的字重；`-1` 用 `labelFontWeight` |
| `capsuleRadius` | -1 | -1–64 | Inline 标题栏右上角那颗玻璃胶囊的圆角（px）。`-1` = 没指定，按 `cornerScale × 20` 折算出满圆；`0` = 直角 |
| `navBarRadius` | -1 | -1–64 | 移动端底边栏那条玻璃药丸的圆角（px）。`-1` = 按 `cornerScale × 28`；`0` = 直角 |

```lua
if operation == "theme" then
  return {
    theme = {
      id = "community.example.paper",
      name = "Paper",
      elements = {
        glassBlurSigma = 0,
        railWidth = 232,
        playerBarHeight = 100,
        groupedCardRadius = 0,
        cornerScale = 0,
        colors = {
          canvas = "#F0EEE6",
          surface = "#FAF9F5",
          ink = "#141413",
          muted = "#87867F",
          hairline = "#CCCBC8",
          highlight = "#E3DACC",
          clay = "#D97757",
          playerSurface = "#141413",
        },
        darkColors = {
          canvas = "#191918",
          surface = "#242423",
          ink = "#F0EEE6",
          muted = "#B5B2A9",
          hairline = "#454540",
          clay = "#E68E70",
        },
      },
    },
  }
end
```

#### 圆角设置（用户侧，`groupedCardRadius` / `cornerScale` 的上位开关）

卡片圆角归皮肤令牌 `groupedCardRadius`（px），组件圆角（按钮、胶囊）归 `cornerScale`
（系数）。用户可以在 **设置 → 外观 → 圆角设置** 里改主意，所以皮肤给的值不是最终值：

| 选项 | 卡片（`groupedCardRadius`） | 组件（`cornerScale`） |
| --- | --- | --- |
| 跟随主题设置（默认） | 用皮肤的 px，设置页显示同一个数（皮肤写 0 → 「0 px（主题）」） | 用皮肤的值 |
| 自行调节 | 用户的滑块 0–32 px **直接替换**（不是乘在皮肤的 0 上） | `px / 16` 缩放 |

`0 px` = 全直角，`16 px` = 组件原本的圆角，`32 px` = 加倍。滑块**一直都在**（以前只在
「自行调节」下出现，多数人根本找不到这个设置）；跟随主题时它显示生效中的角，往里一拖
就自动切到「自行调节」。

为什么手动模式是「替换」而不是「相乘」：皮肤写 `groupedCardRadius = 0` 时，`0 × 任何系数`
仍是 0，滑块就会看起来完全没用。

实现落点：`lib/theme/shape_scale.dart` 的 `AppleShape`（`resolve(followTheme:, customPx:, theme:)`
算组件系数、`cardRadiusOf(context, theme)` 给卡片圆角、`cardPxFor()` 给设置页显示），
`lib/main.dart` 在 `MaterialApp` 外面包一层 `AppleShape`，`lib/theme/apple_design.dart` 的
`buildAppleTheme(cornerScale:)` 覆盖 `ThemeData` 自带的形状（弹窗、输入框、按钮）。

这两个玻璃药丸（窗口胶囊、移动端底边栏）还可以各写一个 px：`capsuleRadius` /
`navBarRadius`。不给（`-1`）时按 `cornerScale × 满圆半径` 折算，给 `0` 就是直角 ——
纸面皮肤通常要 `0`，因为满圆药丸不属于那一版的语言。用户在设置里还能把这两个部件
单独设成「跟随主题 / 跟随全局 / 手动设置」；「跟随全局」用的就是「圆角大小」滑块上
那个 px，不再按部件高度放大。

皮肤作者不必关心用户选了什么：写 `groupedCardRadius` 表达「这一版卡片多圆」、
`cornerScale` 表达「组件多圆」，用户想更方或更圆时自己会去滑块上调。桌面外壳、正在播放页、
播放条、电视模式（十英尺界面）与所有弹窗都吃这套；歌词海报导出
（`lib/lyrics/image_export.dart`）是设计成品，不跟随。

```lua
-- 直角皮肤：卡片、按钮、封面、弹窗、窗口胶囊一起方
elements = { cornerScale = 0, groupedCardRadius = 0, capsuleRadius = 0, navBarRadius = 0 }
```

皮肤令牌是启动时读一次的，但**改设置会重读**：用户在插件设置项或插件页面控件上
动一下，宿主会在 `setting_changed` / `page_event` 之后重新调用插件的 `describe` +
`theme`，把新的 `theme`/`layout` 换上并重绘（`PluginManager._reloadSkin`）。所以
`cornerScale` 这类「用户会调的令牌」请在插件里每次现算，不要把值缓存在模块级变量里；
重新读失败时宿主保留上一份皮肤，不会闪回默认主题。

#### 布局令牌（`layout`）

| 字段 | 默认 | 范围 | 作用 |
| --- | --- | --- | --- |
| `compactInset` | 16 | 0–80 | 紧凑层左右留白 |
| `regularInset` | 24 | 0–120 | 常规层左右留白 |
| `maxContentWidth` | 1180 | 0–3000 | 内容列上限；`0` 跟随窗口 |
| `tabletBreakpoint` | 700 | 320–1600 | 平板断点 |
| `tvInsetFactor` / `tvMaxContentWidth` | .043 / 1560 | 0–.25 / 0–3000 | 电视层 |

#### 正在播放页令牌（`elements`）

监听画布的版心：左栏封面、间距、竖发丝线、右栏阅读面。全部为 `0` 时沿用
内置的等比两栏。

| 字段 | 默认 | 范围 | 作用 |
| --- | --- | --- | --- |
| `nowPlayingArtworkFraction` | .34 | 0–.9 | 左栏宽 = `clamp(W × fraction, min, max)`；`0` 关闭皮肤版心 |
| `nowPlayingArtworkMin` / `nowPlayingArtworkMax` | 240 / 440 | 0–1200 | 上面那条 `clamp` 的下限与上限 |
| `nowPlayingSidePadding` | 0 | 0–200 | 监听画布左右留白；`0` 跟随 4% clamp 28–80 |
| `nowPlayingSidePaddingMax` | 0 | 0–400 | 留白上限 |
| `nowPlayingTitleSize` | 0 | 0–96 | 曲名字号；`0` 跟随 22/26/32 档位 |
| `nowPlayingSubtitleSize` | 0 | 0–72 | 翻译行字号；`0` 跟随 12/14/15 |
| `nowPlayingMetaSize` | 0 | 0–72 | 歌手行字号；`0` 跟随 14/17/19 |
| `nowPlayingCoverRadius` | 0 | 0–64 | 封面圆角；`0` 是直角，同时去掉封面投影 |
| `nowPlayingDockHeight` | 0 | 0–240 | 底部传输 dock 高度；`0` 跟随内置值 |

#### 应用背景令牌（`elements`）

| 字段 | 默认 | 范围 | 作用 |
| --- | --- | --- | --- |
| `backgroundPlayMode` | `''` | `''` / `off` / `nowPlayingStatic` / `nowPlayingDynamic` | `off` 时**完全不构建**专辑色流的绘制层，画布直接铺 `colors.background` |
| `backgroundOpacity` | 1 | 0–1 | 背景绘制层不透明度 |
| `backgroundBlurSigma` | -1 | -1–96 | `-1` 沿用用户偏好，`0` 关闭背景模糊 |
| `backgroundVeilAlpha` | -1 | -1–1 | `-1` 沿用内置 `.60` 遮罩，`1` 完全盖住背景 |

纸面皮肤（无毛玻璃、无专辑色流、封面直角）：

```lua
elements = {
  backgroundPlayMode = 'off',
  backgroundBlurSigma = 0,
  backgroundVeilAlpha = 1,
  glassBlurSigma = 0,
  nowPlayingArtworkFraction = .34,
  nowPlayingArtworkMin = 240,
  nowPlayingArtworkMax = 440,
  nowPlayingSidePadding = 32,
  nowPlayingTitleSize = 30,
  nowPlayingMetaSize = 18,
  nowPlayingCoverRadius = 0,
}
```


`artistSongs({id,limit,offset})` 返回歌手歌曲当前页。评论使用字符串 ID：
`{id,content,author,authorId,avatarUrl,time,location,liked,likedCount,replies}`，
其中回复为 `{author,content}`，时间为 Unix 毫秒。一起听成员为
`{userId,name,avatarUrl}`，所有远程 ID 都应当视作不透明字符串。

### 一起听

一起听是可选能力，是否支持由插件决定：只有在清单或 `describe` 的 `capabilities` 里声明
`listenTogether` 的平台才会出现「创建一起听」入口，没有声明的旧插件行为完全不变。
客户端只做房间状态与心跳，不解析任何平台字段。

| operation | 参数 | 说明 |
| --- | --- | --- |
| `create` | 无 | 创建房间，返回 `roomId`、`inviterId` |
| `createMulti` | `songId`、`playedTime`、`nextSongIds` | 可选，用当前曲目建房；没有 `songId` 时按 `create` 处理 |
| `join` | `roomId`、`inviterId` | 接受邀请 |
| `status` | `roomId` | 查询房间状态与成员；不带 `roomId` 时取当前账号仍在的房间 |
| `leave` | `roomId` | 结束或退出房间 |
| `heartbeat` | `roomId`、`songId`、`playStatus`、`progress`、`playlistVersion` | 每 5 秒一次；`playStatus` 为 `PLAY`/`PAUSE`，`progress` 为毫秒，`playlistVersion` 是上次上报的队列版本 |
| `command` | `roomId`、`command` | 播放指令：`{clientSeq,commandType,formerSongId,playStatus,progress,targetSongId,triggerType}` |
| `syncPlaylist` | `roomId` | 可选，读取房间队列 |
| `syncList` | `roomId`、`playlistVersion`、`playlist` | 可选，上报房间队列与版本 |
| `commands` | `roomId`、`since` | 可选，取两次心跳之间的最新播放指令 |

返回值使用 `{roomId,inviterId,members}`，成员为 `{userId,name,avatarUrl}`；也可以返回
`users` 或 `participants`，字段名可用 `uid`、`nickname`、`avatar`。返回 `code` 时非 200
表示失败。`command` 里的账号标识由插件补全，客户端只给出通用字段。

房间视图还可以携带 `songId`、`playStatus`、`progress`、`playlistVersion`、`playlist`
（`[{id,name,artist,album,coverUrl,durationMs}]`）与 `command`
（`{clientSeq,serverSeq,commandType,formerSongId,targetSongId,playStatus,progress,triggerType,userId}`）。
客户端据此做三件事：心跳带回的曲目变化就是「别人切歌」，版本变化才触发 `syncPlaylist`，
`command` 的 `serverSeq` 单调递增，重复返回的同一条指令不会被执行两次。自己发出去的指令
按 `userId` 忽略，避免两端互相同步。

兼容性：旧插件可以只实现 `create/join/status/leave/heartbeat/command`，返回值也可以不带
`code`；客户端把缺失的 `code` 当作成功，成员列表为空时保留上一次结果。反过来，新插件
跑在旧客户端上也只会收到这六个操作。能力名不区分大小写与分隔符，`listenTogether`、
`listen_together` 和 `listen-together` 等价；`describe` 没有给出 `capabilities` 时沿用清单。

`session` 和登录结果可附带 `signature`、`membership`，供客户端展示资料与会员名称。
可选认证能力 `exportCookie` 启用用户主动导出入口；对应操作返回当前平台 Cookie 字符串。
没有声明该能力时，客户端不会提供导出入口。

流地址允许返回 `headers` 字符串映射。歌词另可返回 `wordTranslation`，与
`translation` 分别保留逐字和逐行翻译。客户端下载和缓存歌曲时会自动保存完整歌词，
插件不需要复制文件或管理本地音乐库。

`describe` 可在 `providers` 同级提供 `media` 数组，声明素材请求规则：

```lua
media = {
  {host="*.images.example.com",
   headers={["Referer"]="https://example.com/"},
   artworkResize={parameter="size",value="{size}x{size}"},
   fallbackHosts={"images2.example.com"}}
}
```

缩图规则、请求头与备用主机由插件声明，Dart 不识别平台域名。不要把账号 Cookie 放入
公共素材规则。敏感音频请求头应随单次 `stream` 结果返回，不会写入队列快照。

预期错误可返回 `{error={code=40,httpStatus=401}}`。`40/41/44` 或 HTTP 401 表示
认证失败，HTTP 429 表示限流，`code=70` 表示当前歌曲或音质不可用；客户端可据此
提示重新登录、保留重试机会或尝试较低音质。错误中不要包含服务正文或凭据。

## 市场源

默认源为 `https://lazer.naominet.dev/plugin`。目录源追加 `/plugins.json`，也接受直接的
JSON 地址。索引格式为 `{schemaVersion:1,plugins:[...]}`；每项至少包含 `id`、`version`、
`name`、`summary` 和 HTTPS `download`，可以附带 `author`、`platforms`、
`minAppVersion`、`sha256`。`name/summary` 可以是字符串或语言标签到文本的映射。
索引中的 ID、版本必须与 ZIP 内清单严格一致；预发布客户端遵循 SemVer 的兼容性比较。


### WebSocket 服务端与权限

`permissions.websocketServer` 是独立于连接权限的监听地址列表。插件管理会列出所申请的
地址和端口，用户必须打开“允许 WebSocket 服务端”后脚本才能监听。默认未授权；仅授予
`websocket` 不会允许创建服务端。撤销权限、停用、升级或卸载插件时关闭其监听端口和连接。
浏览器不能监听 TCP 端口，因此 Web 版的 `host.websocket_server` 返回不支持错误。

地址必须是明确的 IP 地址或 `localhost`，端口为 0–65535；不支持通配域名。
`127.0.0.1:11444` 只授权该回环地址和端口；`0.0.0.0:11444` 才允许监听全部 IPv4
接口。若需要系统分配临时端口，清单声明 `127.0.0.1:0`，调用时也传 `port=0`，
返回值包含实际端口。推荐本地集成使用回环地址。

```lua
-- manifest.json: "permissions": {"websocketServer": ["127.0.0.1:11444"]}
local listener = host.websocket_server({
  operation="listen", id="lyrics", host="127.0.0.1", port=11444, path="/lyrics"
})
-- accept 和 receive 超时返回 nil；timeoutMs=0 只检查已到达的数据。
local client = host.websocket_server({operation="accept", id="lyrics", timeoutMs=0})
if client then
  host.websocket_server({operation="send", id="lyrics",
    clientId=client.clientId, data=host.json_encode({type="hello"})})
end
```

服务端操作：`listen` 返回 `{id, host, port}`；`accept` 返回 `{clientId, address}`；
`clients` 返回客户端 ID 列表；`send` / `receive` 用 `clientId` 选择连接；`broadcast`
返回接收本次发送的在线客户端数量；`close_client` 关闭指定客户端；`close` 关闭服务端
及全部连接。`path` 可限定允许握手的路径。接收到断开的连接后可用 `close_client` 释放
其剩余消息；已断开且消息读取完的连接会自动清理。

客户端仍使用 `host.websocket` 的 `open`、`send`、`receive`、`close`。客户端和服务端
均使用持续订阅，支持多次接收和暂存调用之间到达的消息；超时不会关闭连接。
`timeoutMs` 默认 30000，上限 30000。Lua 调用串行执行，建议后台集成使用短超时或
`timeoutMs=0`，避免长时间阻塞同一插件的播放请求。
每个插件最多 4 个服务端、每个服务端 32 个客户端，以及 16 个主动连接；每条消息最多
1 MB，单个接收队列最多 128 条、4 MB，超限将关闭该连接。文本以字符串表示，二进制
以 0–255 整数数组表示。

### 罗马音 / 音译歌词

歌词返回值可提供 `romanization`（时间轴 LRC）和 `wordRomanization`（LRC 或 YRC）作为
独立音译轨道；兼容别名分别为 `rlyric` / `romanLyric` / `romaji` 和 `yromalrc`。
逐行 `lines` 也可直接返回 `romanization`（或 AMLL 的 `romanLyric`）、`translation`
（或 `translatedLyric`）及 `startMs`。原文、翻译和罗马音会分别匹配并保存到离线缓存。

```lua
return {{synced=true,
  lrc="[00:01.00]君へ",
  translation="[00:01.00]给你",
  romanization="[00:01.00]kimi e"
}}
```

也可返回 `ttml`，使用 [AMLL TTML 约定](https://github.com/amll-dev/applemusic-like-lyrics/blob/main/packages/docs/src/content/docs/en/guides/lyric/ttml.md)
的 `ttm:role="x-roman"` 和 `ttm:role="x-translation"`，或 Apple metadata
`transliterations` / `translations` sidecar 与 `itunes:key` / `for` 关联。用户导入或音频旁的
`.ttml` 文件使用相同解析器。普通 LRC 无明确音译标记时不会凭语言或重复时间戳猜测音译。

设置 → 歌词 → 显示罗马音默认开启，关闭后正在播放、桌面/悬浮歌词及歌词导出均隐藏
音译，保留原文与翻译。没有提供音译的行不占用额外空间，也不会自动生成罗马音。


### 独立 HTML 前端

独立 HTML 前端的做法见上文「独立前端与隐私资料」：把 HTML/CSS/JS 放进包里，用
`host.resource` 读取，再通过已授权的 TCP / WebSocket 服务发给浏览器；不需要 WebView、
远程 JavaScript 或 npm。仓库里现在只附带网关与主题两个示例，不含可运行的前端页面。

后台服务可用 `host.timer({id="bridge",intervalMs=100})` 注册唤醒，收到
`call("timer",{id="bridge"})` 后短暂轮询 socket。`operation="cancel"` 取消指定 ID，
`operation="list"` 返回当前 ID 列表。重复注册替换旧计时器；最多 4 个，周期必须为
100–60000 的整数毫秒。不额外授予数据、网络或文件权限。

每个 timer 最多一个运行中或串行队列中等待的回调，慢操作期间的 tick 合并丢弃，
不会累计任务。重设或取消不会释放未完成回调的名额，全插件最多 4 个未完成 timer 回调。
关闭、重置、禁用插件时全部清理。取消后已经进入 VM 队列的回调可能执行一次，
因此服务的回调还应检查自身运行标志。不要在回调内永久循环；所有回调仍受现有 VM 预算约束。

## 正在播放页入口

在 `host.add_page` 的页面描述中设置 `nowPlaying = true`，播放器右上角就会显示该页的图标和标题。多个插件页面共用一个选择菜单。页面内容与设置中的插件页面同步更新。

```lua
host.add_page({id = "notes", title = "歌曲笔记", icon = "lyrics", nowPlaying = true, elements = {}})
```
