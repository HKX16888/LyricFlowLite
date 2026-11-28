# LyricFlowLite 锁屏歌词（精简重写版）

iOS 17 · Dopamine Rootless 锁屏歌词 tweak。**保留 iOS 原生锁屏播放器**，歌词作为轻量悬浮层叠加在原生播放器之上。

与原版 `com.danny.lyricflow` 的核心区别：

| 项 | 原版 1.4.1 | LyricFlowLite |
|---|---|---|
| 锁屏播放器 | 隐藏原生 + 自带播放器卡片 | ✅ 保留 iOS 17 原生播放器 |
| 歌词渲染 | Metal 液态玻璃（重特效） | 纯 UIKit/CALayer（轻量、省电） |
| 长按偏移 | 有，但无开关 | ✅ 独立开关 |
| 搜索歌词繁转简 | 无 | ✅ 繁转简后再搜索 |
| 双语翻译 / 逐字卡拉OK | 有 | ✅ 保留 |

## 已实现功能

1. **原生播放器 + 悬浮歌词**：不隐藏 iOS 17 锁屏 Now Playing，歌词层悬浮在中下部（时钟与通知之下、播放器区域之上）。
2. **滚动歌词**：上一行 / 当前行 / 下一行三段式，当前行高亮放大。
3. **逐字卡拉OK**：有逐字时间轴（YRC/QRC）时，当前行逐字扫光着色。
4. **双语翻译**：网易云 `tlyric` 等翻译按时间对齐到当前行下方。
5. **长按偏移（可开关）**：长按歌词层弹出偏移 HUD，上下拖动微调偏移（200pt ≈ 1 秒），松手保存；按曲目持久化。设置面板可完全关闭。
6. **歌词搜索 + 繁转简**：本地缓存 → LRCLIB → 网易云 → QQ音乐；若标题/歌手含繁体，先转简体再搜索，搜不到再回退原始关键字。
7. **性能**：0.5s 一次的本地 MediaRemote 查询 + 复用三个 `UILabel`，无 Metal、无逐帧重建滚动视图。

## 目录结构

```
LyricFlowLite/
├── Makefile                 # 主 Makefile（tweak + prefs 子项目）
├── control                  # deb 包信息
├── LyricFlowLite.plist      # 注入 filter（仅 SpringBoard）
├── Tweak.x                  # 主逻辑：hook 锁屏控制器 + MediaRemote 监听 + 定时推进
├── LFPreferences.h/.m       # 偏好管理（含长按偏移开关、偏移持久化）
├── LFLyricParser.h/.m       # 歌词解析（LRC / TTML / YRC / QRC）
├── LFLyricFetcher.h/.m      # 歌词搜索（LRCLIB / 网易云 / QQ音乐 + 繁转简 + 缓存）
├── LFLockScreenOverlay.h/.m # 锁屏歌词悬浮层（滚动/卡拉OK/双语/长按偏移）
└── LyricFlowLitePrefs/      # 设置面板
    ├── Makefile
    ├── entry.plist
    ├── Info.plist
    ├── LFPRootListController.m
    └── Resources/Root.plist
```

## 无 Mac 也能编译（GitHub Actions 云编译，推荐）

本工程已内置 `.github/workflows/build.yml`，免费利用 GitHub 的 macOS 云端机器自动编译出 `.deb`，全程不需要你本机装任何环境。

**操作步骤：**

1. 打开 [github.com](https://github.com) 注册/登录一个账号。
2. 点右上角 **+** → **New repository**，仓库名随意（如 `LyricFlowLite`），**不要**勾选「Add a README」，点 Create。
3. 进入刚建的仓库，点 **Add file → Upload files**。
4. 把 `LyricFlowLite` 文件夹里的**全部内容**拖进上传框（务必包含 `.github` 这个隐藏目录，里面有编译脚本；macOS 下隐藏目录按 `Cmd+Shift+.` 可见）。
5. 点 **Commit changes** 提交。
6. 提交后云端**自动开始编译**。点顶部 **Actions** 标签，能看到名为 `Build LyricFlowLite` 的任务在跑（首次约 5~10 分钟）。
7. 等它变绿（✅），点进去，在页面底部 **Artifacts** 区域下载 `LyricFlowLite-deb`（一个 zip）。
8. 解压得到 `com.danny.lyricflowlite_2.0.0_iphoneos-arm64.deb`，传到 iPhone 用 Filza / Sileo / 终端 `dpkg -i` 安装即可。

> 如果之后改了代码再 push 一次，Actions 会自动重新编译并生成新 deb。

## 编译步骤（需要 macOS + theos）

```bash
# 1. 安装 theos 与 iOS 17 SDK（假设已装好）
# 2. 编译（生成 .deb，Dopamine rootless 自动装到 /var/jb）
cd LyricFlowLite
make package        # 生成 packages/com.danny.lyricflowlite_2.0.0_iphoneos-arm64.deb
make install        # 需要 SSH 到设备，或手动传到设备安装

# 只编译不打包
make
```

- 需要 `THEOS` 环境变量指向 theos 目录，且 SDK 里含 iOS 15+ SDK。
- 依赖 `ldid` 签名（theos 自带）。
- 架构：`ARCHS = arm64 arm64e`，Dopamine 环境两者都可用。

## 安装

1. 把生成的 `.deb` 传到 iPhone（Filza / Sileo / Zebra / 终端 `dpkg -i`）。
2. 安装后 `ldrestart` 或重启 SpringBoard（`sbreload`）。
3. 到「设置」→「LyricFlowLite 锁屏歌词」调整开关。
4. 锁定屏幕，播放任意音乐（Apple Music / 网易云 / QQ音乐），歌词会悬浮在原生播放器上方。

## 可调项

- **歌词层位置**：`Tweak.x` 里 `attachOverlayIfNeeded` 的 `CGRectMake(0, H * 0.30, W, H * 0.38)`，改 y/height 即可上移/下移歌词层。
- **偏移灵敏度**：`LFLockScreenOverlay.m` 里 `handleLongPress:` 的 `dy / 200.0`，改 200 可调灵敏度。
- **定时器频率**：`Tweak.x` 里 `timerWithTimeInterval:0.5`，改更小更流畅、更大更省电。

## 修复记录（针对原版 1.4.1 的「歌词显示两秒就消失」bug）

**根因**（对比 1.3.0 / 1.4.1 二进制反汇编确认）：1.4.1 在 `LFMediaEngine.ingestNowPlayingDictionary:` 里新增了「NowPlaying info 的 title 为空、但当前仍有 track 时，调用 `scheduleDeferredTrackClear` 延迟 **1.6 秒**清空曲目」的逻辑。网易云 / 酷狗 / QQ音乐在**正常播放中会间歇性上报一次 title 为空**的 MediaRemote info，误触发这个延迟清除，于是歌词显示约两秒就被清掉。1.3.0 无此逻辑，故正常。

**本版的修复**：`Tweak.x` 里 `refreshNowPlaying` 遇到 title 为空时**不再立即清空**，改为「5 秒宽限期」——期间若恢复 title 则取消；到期仍无 title 才真正清空。既能容忍网易云/酷狗的瞬时上报，又能在真正停止播放后清理。

## 注意事项

- 歌词搜索依赖公开接口（LRCLIB / 网易云 / QQ音乐），接口变化可能导致搜索失效，可自行替换 `LFLyricFetcher.m`。
- 逐字卡拉OK仅在源歌词带逐字时间轴（YRC/QRC）时生效，LRC/TTML 只有行级滚动。
- 繁转简用系统 `CFStringTransform`（ICU `Traditional-Simplified`），iOS 15+ 内置可用。

## 许可

重写版仅供个人学习使用。原插件 `com.danny.lyricflow` 版权归原作者 Danny 所有。
