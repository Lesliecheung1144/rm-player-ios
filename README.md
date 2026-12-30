# RM 播放器（RPG Maker MV/MZ iOS 小壳）

一个通用的 iOS 壳，用 WKWebView 运行 RPG Maker MV/MZ 的 HTML5 游戏。
**壳与游戏数据分离**：IPA 只有几 MB，游戏文件留在你手机的「文件」里原位置读取，不复制、不打包进 IPA。

- 显示名：RM 播放器
- Bundle ID：`com.leslie.rmplayer`
- 最低 iOS 14，iPhone + iPad，横屏全屏
- 未签名 IPA：用 LiveContainer 导入，不占签名位；也可用 TrollStore / 签名工具

## 使用步骤

1. 把未签名 IPA 导入 LiveContainer 安装并打开。
2. 点「选择游戏文件夹」，**只选最外层文件夹**（例如 PC 文件夹）。
   壳会自动递归查找 `www/index.html`，或任意含 `index.html` 且同级有 `js/data/img` 的目录；
   找到多个候选时会列出来点选。
3. 弹窗显示诊断信息（根目录、引擎 MV/MZ、核心脚本、各子目录文件数），点「开始游戏」。
4. 之后每次打开直接进游戏。游戏里点右上角半透明「☰」（可拖动）：
   开关虚拟按键、开关帧率显示（左上角小号 FPS）、开关低清模式
   （渲染分辨率限制为 1 倍，切换会重新加载游戏）、看诊断信息、
   更换游戏文件夹、清除存档数据。三个开关状态都会记住。

## 说明与已知限制

- 存档保存在壳的 WebKit 数据里（localStorage / IndexedDB），换游戏文件夹不会自动清；
  「清除存档数据」会清掉壳里所有游戏的存档，操作前有确认弹窗。
- 游戏文件必须已完整下载到手机本地（iCloud 里带云朵图标的先点下载），
  否则自动查找可能找不到或读文件失败。
- `movies/` 里的 webm 视频在 iOS 上可能播不了，mp4（H.264）才稳。
- 音频：iOS 的 WebAudio 解不了 Ogg Vorbis，壳内嵌了 stb_vorbis
  WASM 解码器（离线，无联网）接管 `decodeAudioData`，并对
  .m4a/.ogg 做同名扩展名回退，所以只带 ogg 的游戏也能出声，
  BGM 的 LOOPSTART 无缝循环由引擎读注释实现、不受影响。
- 依赖 NW.js / Node 的插件（`require('fs')` 等）在 iOS 壳里无法工作；
  纯网页插件一般没问题。
- v1 只支持选文件夹，不支持导入 zip（几 GB 的 zip64 解压风险高，先不做）。

## 构建

GitHub Actions（macos-26-intel）关签名编译，产物为 artifact
`RMPlayer-unsigned-ipa`。本地工程为手写 `RMPlayer.xcodeproj`，无第三方依赖，
不需要 xcodegen / CocoaPods。
