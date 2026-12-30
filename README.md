# RM 播放器（RPG Maker MV/MZ iOS 小壳）

一个通用的 iOS 壳，用 WKWebView 运行 RPG Maker MV/MZ 的 HTML5 游戏。
**壳与游戏数据分离**：IPA 只有几 MB，游戏文件留在你手机的「文件」里原位置读取，不复制、不打包进 IPA。

- 显示名：RM 播放器
- Bundle ID：`com.leslie.rmplayer`
- 最低 iOS 14，iPhone + iPad，横屏全屏
- 未签名 IPA：用 LiveContainer 导入，不占签名位；也可用 TrollStore / 签名工具
- 当前版本：1.10 (build 11)（覆盖导入时认这个版本号，确认真的换上了新版）

## 使用步骤

1. 把未签名 IPA 导入 LiveContainer 安装并打开。
2. 点「选择游戏文件夹」，**只选最外层文件夹**（例如 PC 文件夹）。
   壳会自动递归查找 `www/index.html`，或任意含 `index.html` 且同级有 `js/data/img` 的目录；
   找到多个候选时会列出来点选。
3. 弹窗显示诊断信息（根目录、引擎 MV/MZ、核心脚本、各子目录文件数），点「开始游戏」。
4. 之后每次打开直接进游戏。游戏里点右上角半透明「☰」（可拖动）：
   开关虚拟按键、开关帧率显示（顶部居中 FPS）、开关低清模式
   （渲染分辨率限制为 1 倍，切换会重新加载游戏）、开关诊断日志、
   复制诊断日志、作弊菜单、禁用游戏作弊菜单开关、恢复声音、
   重载游戏、看诊断信息、更换游戏文件夹、清除存档数据。
   开关状态都会记住。
5. 出问题时（没声音、黑屏、报错）：☰ 菜单里开「诊断日志」，
   屏幕左下角会出现最近 15 条日志（红=错误、黄=警告、白=信息），
   截图发回即可定位；也可以点「复制诊断日志」，把完整日志
   （最近 200 条，含壳版本和游戏信息）粘贴发回。

## 作弊菜单

- 「禁用游戏作弊菜单」默认开：搬运/移植时加进游戏的作弊脚本
  （文件名含 cheat 或以 zzz_ 开头，如 ZZZ_CheatMenu.js）会在加载时
  被剥掉不运行，相关配置请求返回空内容；游戏文件本身不改。
  关掉开关并重新加载即可恢复原样对比。剥掉了什么会记进诊断日志。
- 小壳自带「作弊菜单」（☰ 菜单里打开）：金钱 +10000 / 设为 999999、
  全队回复、全队升 1 级 / 满级、全部物品/武器/防具各 +1、
  倍速 1x/2x/3x、无遇敌开关、随时存档，以及开关/变量编辑器
  （可按名字搜索，点按切换开关、改变量值）。回想/CG 解锁一般是
  把「开关」页里名字含 CG、回想、解锁的开关打开，改完在游戏里存档。
  所有修改只改当前游戏状态，由游戏自身存档落盘。

## 说明与已知限制

- 存档走大容量存档桥：localStorage 被接管为按游戏隔离的原生文件存储
  （WKWebView 自带 localStorage 配额只有几 MB，大存档/全局存档会爆）；
  旧版 localStorage 存档首次启动自动迁移、不丢进度。IndexedDB 仍在
  WebKit 数据里。「清除存档数据」会清掉所有游戏的原生存档 + WebKit 数据，
  操作前有确认弹窗。
- 游戏文件必须已完整下载到手机本地（iCloud 里带云朵图标的先点下载），
  否则自动查找可能找不到或读文件失败。
- `movies/` 里的 webm 视频在 iOS 上可能播不了，mp4（H.264）才稳。
- 音频：iOS 的 WebAudio 解不了 Ogg Vorbis，壳内嵌了 stb_vorbis
  WASM 解码器（离线，无联网）接管 `decodeAudioData`，并对
  .m4a/.ogg 做同名扩展名回退，所以只带 ogg 的游戏也能出声，
  BGM 的 LOOPSTART 无缝循环由引擎读注释实现、不受影响。
  壳使用 playback 音频会话，不受静音键影响；首次触摸会解锁
  音频并重播当前 BGM。加密音频（.rpgmvo/.rpgmvm）由引擎解密后
  交给解码器，明文 ogg/m4a 都能接住。切后台再回来会自动恢复
  声音（resume 超时重试、必要时 suspend 后再 resume）；长时间
  切后台后仍无声时点 ☰「恢复声音」。
- 插件兼容垫片：引擎报错（Graphics.printError / SceneManager.onError）
  的 name+message 会记入诊断日志；Drill 全局存档延迟存储缺失的
  DrillUp.g_COGS_* 字段自动补齐，其 save/load 失败只记日志不崩游戏。
  「Save data too big!」只是 MV 的大小警告，存档桥不设配额，
  存档仍会写入。
- 依赖 NW.js / Node 的插件（`require('fs')` 等）在 iOS 壳里无法工作；
  纯网页插件一般没问题。
- v1 只支持选文件夹，不支持导入 zip（几 GB 的 zip64 解压风险高，先不做）。

## 构建

GitHub Actions（macos-26-intel）关签名编译，产物为 artifact
`RMPlayer-unsigned-ipa`。本地工程为手写 `RMPlayer.xcodeproj`，无第三方依赖，
不需要 xcodegen / CocoaPods。
