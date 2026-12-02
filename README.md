<p align="center">
  <img src="docs/images/mascot.png" width="220" alt="The Lazer mascot">
</p>

<h1 align="center">Lazer</h1>

> **Lazer 已迁移**
>
> Lazer 已迁移至 [Sunrise-codes/Lazer](https://github.com/Sunrise-codes/Lazer)。请在新仓库提交 issue 和 pull request。旧仓库 `chuxuehaocai/Lazer` 仅保留历史记录。

<h3 align="center">
  交流群：点击链接加入群聊【Take lazer】：<a href="https://qm.qq.com/q/FR8H7OzrCQ">https://qm.qq.com/q/FR8H7OzrCQ</a>，群号是 1137280545
</h3>

<p align="center">
  <a href="https://qm.qq.com/q/FR8H7OzrCQ"><img alt="QQ 群：1137280545" src="https://img.shields.io/badge/QQ%E7%BE%A4-1137280545-12B7F5?style=for-the-badge&logo=tencentqq&logoColor=white"></a>
</p>

<p align="center">
  <a href=".github/workflows/build.yml"><img alt="构建工作流" src="https://img.shields.io/badge/build-GitHub%20Actions-6C8EBF"></a>
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3.47.0-54C5F8?logo=flutter&logoColor=white">
  <img alt="version" src="https://img.shields.io/badge/Lazer-v2.0.300-8E7CC3">
  <img alt="platforms" src="https://img.shields.io/badge/Windows%20%C2%B7%20macOS%20%C2%B7%20Linux%20%C2%B7%20Android%20%C2%B7%20iOS-7FB6A4">
  <img alt="web demo" src="https://img.shields.io/badge/Web%20Demo-Vercel-000000">
  <a href="https://lazer.naominet.dev/docs"><img alt="Lua 插件文档" src="https://img.shields.io/badge/Lua%20plugin%20docs-lazer.naominet.dev%2Fdocs-F04450"></a>
  <a href="LICENSE"><img alt="license" src="https://img.shields.io/badge/license-AGPL--3.0--or--later-4C9A7A"></a>
</p>

<p align="center">
  <b>一个用 Flutter 手写的音乐客户端。</b><br>
</p>

<p align="center">简体中文 | <a href="README.en.md">English</a></p>

---

## 它都会些什么

**听歌**

- 真实曲库、搜索、推荐歌单、私人雷达、账号与收藏。
- 歌手主页有热门歌曲和分页专辑；专辑详情带简介与完整曲目，点名字就钻进去了。
- 收藏的专辑在资料库单独成页：封面墙随滚动续页，按专辑名、歌手一筛就找到想听的那张。
- 热门 / 最新评论、分页加载、点赞与取消点赞。游客可以看，想说话就先登录。
- 网络源：WebDAV、SMB、SFTP、FTP 直接连 NAS，浏览、整目录播放、扫描入库；网络电台和 RSS 播客订阅在同一页，播客记得每一集听到哪。
- 系统媒体控件：Windows、macOS、Linux、Android、iOS 都认得它；通知、锁屏与灵动岛会跟着唱到哪一句。

**歌词**

- LRC / YRC 解析、逐字 emphasized 弹簧、35% 焦点带、渐进遮罩与距离模糊。
- 字号、字重随手调，改完立刻预览；多选复制、导出成 PNG 也可以。
- 跟着音乐滚，手动翻过歌词后会平滑地回到跟随。
- 桌面歌词：Windows 把歌词放进 explorer 桌面层（壁纸上方、普通窗口下方、鼠标穿透），
  macOS / Linux / Windows 另有可拖动的悬浮歌词窗；默认 3 行，可设 1–5 行，共用同一套弹簧渲染。
- 桌面歌词左侧把手可拖动位置并记住；播放进度每 50ms 同步一次，间奏显示呼吸小点。

**界面**

- 全平台共用一套 Apple 风格界面、主题与弹簧动画：语义化系统色与字阶、玻璃导航、分组列表，还有从封面取色的主题。
- 桌面是侧边栏加完整播放条，手机是底部标签栏加迷你播放器；两边是同一套页面和状态。
- 布局可以强制桌面 / 移动，DPI 80–175%，车机形态自动放大到 135%。
- 大屏幕模式：电视和投影自动进入，遥控器方向键在封面货架、资料库网格与播放条之间按位置移动。
- 简体中文、繁体中文、日语、英语四种界面。

**细节**

- 滚动惯性与加速度可调，进度条刻度带触感反馈。
- 没缓存的歌先攒够十秒再开口，开头不再一顿一顿；已下载和已缓存的歌照旧秒开。
- 页面、弹窗和控件采用可中途打断、反向衔接的弹簧动画；拖动直接跟手，松手后延续当前速度，支持减少动态效果。
- 浏览背景默认限制为 30fps，播放背景默认跟随屏幕刷新率，帧率和渲染精度分别设置；隐藏页面和静态背景停止持续绘制。设置里能打开实时帧率浮层。
- 正在播放页有 AMLL 网格背景、封面与歌词互切、队列与评论面板，还有 M / L / Q / C / F 一把快捷键。
- 定时停止支持多个每天重复的时间点。到点暂停一次并保留队列和进度，之后可手动继续。

## 写个插件

Lazer 不自带流媒体网关，接哪个平台由插件决定。插件可以用 Lua 写，也可以编译成
WebAssembly 模块：两者都通过 JSON 与宿主交换数据，WASM 通过 `lazer.host_call`
导入使用与 Lua 相同的 `host.*` 能力与权限模型。

- Lua：看 **[lazer.naominet.dev/docs](https://lazer.naominet.dev/docs)**——清单字段、`call()`
  的操作表、`host.*` 接口、权限模型和上架流程都在那一份里。
- Wasm：看 [docs/wasm-plugins.md](docs/wasm-plugins.md)——ABI、资源上限、生命周期和排查；
  [示例插件](examples/wasm/example.wasm.catalog-1.0.0.zip)可以直接在插件管理里导入。

装插件、翻别人的插件在 [lazer.naominet.dev/plugin](https://lazer.naominet.dev/plugin)。

## 开始折腾

需要 **Flutter 3.47.0 stable**。

`lua_dardo_plus` 从 pub.dev 获取。依赖解析后运行补丁脚本，保持 Lua 插件的异步调用行为：

```sh
flutter pub get
dart tool/patch_lua_dardo_plus.dart
flutter analyze
flutter test
flutter run
```

### Web 版与 Vercel 部署

Web 版直接由本仓库的 `lib/main.dart` 编译，和桌面、移动端共用同一套 Dart UI、插件运行时与状态层。线上地址是 [player.naominet.dev](https://player.naominet.dev)。

> 中国大陆访问：Flutter Web 默认从 `www.gstatic.com` 加载 CanvasKit，该域名在大陆不可达，首次打开会一直停在加载页。构建时必须加 `--no-web-resources-cdn`，让 CanvasKit 跟随站点一起部署到 `build/web/canvaskit/`。

### 自动部署

`.github/workflows/web-demo.yml` 在每次推送 `nextgen`（以及 `v*` 标签）时编译 Web 构建、打包成 Vercel Build Output API 目录并 `vercel deploy --prebuilt --prod`，站点 [player.naominet.dev](https://player.naominet.dev)（Vercel 项目 `lazer_demo` 的自定义域名）不需要本机参与。仓库需要配置 `VERCEL_TOKEN`（Vercel → Account Settings → Tokens）；未配置时工作流只构建不部署，并在日志里给出告警。PR 只跑构建和产物校验。

### 本机部署

Vercel 的构建机没有 Flutter，Windows 上的 `vercel build` 也会在拉起构建命令时失败，所以先在本机编出 `build/web`，再打包成预构建目录：

```sh
# 1. 构建静态站点
flutter pub get
dart tool/patch_lua_dardo_plus.dart
flutter build web --release --no-web-resources-cdn

# 2. 打包成 Build Output API 目录（写入本仓库 .vercel/output）
node ci/vercel-web/prepare-output.js

# 3. 部署到 Vercel（CLI 已登录；项目与团队从这两个变量取，不依赖 .vercel/project.json）
export VERCEL_ORG_ID=team_38TeUJcXlno06LvmAuureTRh
export VERCEL_PROJECT_ID=prj_4G5sAItdYPHxXo6DX0Dfjy2bvr7v
vercel deploy --prebuilt --prod
```

首次在新账号部署需要先建项目并关闭 SSO 保护，否则公开域名会被登录页挡住：

```sh
vercel project create lazer_demo --non-interactive
vercel project protection disable lazer_demo --sso --yes
```

说明：

- 静态产物来自本仓库的 `build/web`，函数代码以 `ci/vercel-web/api/` 为准。本地和 CI 都用本仓库的打包脚本，避免壳工程副本不同步。脚本给 CanvasKit、入口 JS、字体和其他资源分别生成内容哈希并设置一年 `immutable` 缓存；HTML 保持重验证，启动脚本内联，字体与入口并行加载。仅更新翻译或图片时不会使字体和引擎缓存失效。
- 引擎的加载顺序被重排过：`canvaskit.js` 只有约 25 KB，紧随其后的 `canvaskit.wasm`（Chromium 变体 5.4 MB）才是真正的下载量，而 Flutter 要等入口脚本执行完才会去取它。打包脚本把每个变体的 `canvaskit.js` 换成一层包装模块，并把真正的胶水层改名为 `canvaskit.glue.js`；`index.html` 里内联的预取脚本在 HTML 解析阶段就开始按 4 段 Range 并行下载 wasm（每段独立重试，先探测一次确认源站对未压缩表示做 Range），拼装后按 SHA-256 校验，再以 `blob:` URL 交给胶水层。任何一步失败——没有预取、变体不符、校验失败、源站不支持 Range——都退回 Flutter 原本的单次请求。`--mirror https://cdn.example.com/lazer`（或 `LAZER_ENGINE_MIRRORS`）可以再加同构镜像：预取会在主站卡住 4 秒后同时向镜像发同一段请求，先到的获胜。
- Web 使用 `web/assets/assets/fonts/` 里的 MiSans 子集（覆盖 GB2312、Big5 一级、JIS 一级和界面字符串），Vercel 打包进一步使用 WOFF2，四个字重合计约 5.25 MB，原 TTF 合计约 9.79 MB。安装 `fonttools`、`brotli` 后运行 `python tool/subset_web_fonts.py` 可同时重建 TTF/WOFF2；原生构建继续使用完整字体。资源来自站点自身，无需访问 Google 字体/引擎 CDN。
- `/api/plugin-http` 固定部署在香港 `hkg1`，避免默认美国区域到大陆音乐服务的往返。代理限制请求时长与响应大小，响应不缓存。大陆实际访问速度仍受跨境线路影响，Vercel 不提供大陆计算节点。
- Web 的“设置 → 网络代理 → Web 出口 IP”独立保存客户端 IP 国家/地区，默认中国大陆，另提供 Vercel 全部 19 个计算区域覆盖的 15 个国家/地区，切换后下一次插件请求立即生效。它选择 `X-Real-IP` / `X-Forwarded-For` 的地址，仅对信任这类请求头的上游有效，**不改变真实网络出口或分配独享 IP**。大陆保留原 api-enhanced 网段；其余使用有来源记录的 RIR 注册地快照，注册地与上游 GeoIP 判定可能不同。Vercel 的真实出口为动态地址，并无公开固定网段；真实大陆出口需要另行提供大陆代理。[Vercel 地区列表](https://vercel.com/docs/regions) · [出口 IP](https://vercel.com/docs/networking/static-ips)
- `api/plugin-http.js` 只接受调用方插件清单声明的 HTTPS 域名，拒绝 loopback、私网、链路本地和 metadata 地址；浏览器或插件不能覆盖代理生成的客户端 IP 请求头。更新非大陆地址快照可运行 `node ci/vercel-web/update-forwarded-ip-ranges.js`。
- 上传的 Lua 插件按不受信任代码处理；生产环境仍应配置域名白名单、限流和日志脱敏。

## 自动构建

向 `nextgen` 推送代码后，[构建工作流](.github/workflows/build.yml)
会先检查代码，再构建下面的产物。推送 `v*` 版本标签会在所有构建成功后自动创建 GitHub Release；
带 `-beta.1` 等后缀的版本会标为预发布。文件名统一为 `Lazer-<系统>-<架构>`。

| 产物 | 说明 |
| --- | --- |
| `Lazer-Windows-x86_64.zip` | EXE、依赖库、资源与 Visual C++ 运行库 |
| `Lazer-macOS-aarch64.zip` | Apple Silicon App |
| `Lazer-Linux-x86_64.AppImage` | Linux x86_64，包含 GTK 与 libmpv |
| `Lazer-Linux-aarch64.AppImage` | Linux ARM64，使用原生 ARM runner 构建 |
| `Lazer-Android-universal.apk` | 通用 APK，使用仓库密钥库中的发布签名（详见[构建说明](docs/builds.md#android-release-signing)） |
| `Lazer-iOS-aarch64.ipa` | 未签名的 iOS 真机 IPA |

构建完成后，在对应运行页面的 **Artifacts** 中下载，需登录 GitHub，保留 30 天。
Windows 请完整解压后运行；AppImage 下载后先 `chmod +x`；
macOS 包使用 ad-hoc 签名，IPA 需要自行签名后安装。

更多说明书：[构建说明](docs/builds.md) · [系统媒体控件](docs/system-media.md) · [正在播放](docs/now-playing.md) · [定时停止](docs/scheduled-pause.md) · [车机形态](docs/car-head-unit.md) · [大屏幕模式（Android TV）](docs/android-tv.md) · [Lua 插件开发](https://lazer.naominet.dev/docs)（[运行时实现说明](docs/lua-plugins.md)） · [音乐平台架构](docs/music-gateways.md) · [网络源](docs/network-sources.md) · [统一界面](docs/ui.md) · [第三方声明](THIRD-PARTY-NOTICES.md)

## 参考与致谢

- ESP32 版本：[Lazer for ESP](https://github.com/sanmingsaxian/lazer-for-esp)。
- 正在播放页版式参考 [AMLL Player](https://github.com/amll-dev/amll-player)。
- 歌词动画参考 [Apple Music Like Lyrics](https://github.com/amll-dev/applemusic-like-lyrics)。
- 还有屏幕前的你

<p align="center">
  <img src="docs/images/mark.png" width="44" alt="Lazer">
  <br>
  <sub>AGPL-3.0-or-later · 第三方组件与素材见 THIRD-PARTY-NOTICES.md</sub>
</p>
