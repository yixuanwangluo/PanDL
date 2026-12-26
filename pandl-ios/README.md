# 网盘下载 iOS 版（PanDL）

安卓版 PanDL（com.pan.dl）的 iOS 移植：免登录下载夸克、UC、蓝奏、小飞机、光鸭分享链接里的文件。

## 功能

- 粘贴分享链接 → 解析出文件列表 → 点“下载”或“全部下载”。
- 带提取码的分享会提示输入提取码。
- 多线程分片下载（默认：夸克 8 / UC 16 / 蓝奏 8 / 小飞机 8 / 光鸭 8），可在设置里改线程数和分片大小。
- 下载进度、速度、已完成显示；下载完显示“下载完成”。
- 文件保存在 App 的“文稿”文件夹，在系统“文件”App 里查看。
- 重名文件自动保存为“名字 (1).ext”。

## 怎么拿到 .ipa（自签安装）

这个工程不带任何签名，编出来的是**未签名**的 .ipa，需要你自己用证书签：

1. 把这个仓库推到你自己的 GitHub（新建一个仓库，把这里所有文件传上去）。
2. 推到 `main` 分支后，GitHub Actions 会自动跑 `Build unsigned IPA`，几分钟后在那次运行的 Artifacts 里下载 `PanDL-unsigned`（里面是 `PanDL-unsigned.ipa`）。
3. 用 ESign / Scarlet / AltStore / SideStore 这类工具，导入这个 .ipa 并用你自己的证书签名安装。

也可以在 GitHub 网页上点 Actions → Build unsigned IPA → Run workflow 手动触发一次。

## 在自己电脑上编（有 Mac + Xcode 时）

```sh
xcodebuild -project PanDL/PanDL.xcodeproj -scheme PanDL \
  -configuration Release -archivePath build/PanDL.xcarchive archive \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
mkdir -p Payload
cp -R build/PanDL.xcarchive/Products/Applications/PanDL.app Payload/
zip -r PanDL-unsigned.ipa Payload
```

要求：Xcode 15+，iOS 17.0+，iPhone。

## 文件结构

```
PanDL/
  PanDL.xcodeproj/            Xcode 工程（无签名配置）
  PanDL/
    PanDLApp.swift            入口
    ContentView.swift         界面（链接输入、文件列表、进度、设置）
    DownloadViewModel.swift   状态管理（解析、下载、全部下载）
    Models.swift              数据模型、平台识别、文件名/大小工具
    HTTPClient.swift          网络层（URLSession、cookie、不跟随 302、真实大小探测）
    AES.swift                 AES-128-ECB（小飞机信封，CommonCrypto）
    Downloader.swift          多线程分片下载（Range 并行、重试、超时、大小校验）
    Drives/
      ShareDrive.swift        五盘共用协议 + 常量
      QuarkDrive.swift        夸克（token → detail → rich_text/preview）
      UCDrive.swift           UC（token → detail → file/download）
      LanzouDrive.swift       蓝奏（filemoreajax / downprocess / acw_sc__v2）
      FeijipanDrive.swift     小飞机（AES-ECB 信封 + recommend/list + redirect）
      GuangyaDrive.swift      光鸭（token + 列表 + 直链，免登限 100MB）
    Info.plist
    Assets.xcassets/
.github/workflows/build-ipa.yml   云端编译（未签名 .ipa）
```

## 协议要点（移植自安卓版 Python 引擎）

- **夸克**：token → detail 递归列目录 → `rich_text/preview` 取直链（主通道；video/preview 已死）。**取链前会重新列一遍分享刷新 `share_fid_token`**——token 与匿名会话绑定，旧 token 取链必 403 code 41020，这是安卓版证实过的关键修复。
- **UC**：与夸克对称；`file/download?pr=UCBrowser&fr=wechat` 匿名通道，下载请求头 Referer = 直链 + `\`。
- **蓝奏**：提取码页 → `filemoreajax.php` 列文件；文件页 → iframe → `downprocess` → `{dom}/file/{url}` → 先遇 `acw_sc__v2` 挑战，同一会话内带 cookie 重试才给 302。挑战算法（box 重排 + 与掩码逐字节 XOR）直接移植，不跑 JS。列表大小是四舍五入的显示值，下载前用 Range 0-0 探真实大小。
- **小飞机**：AES-128-ECB（key `dingHao-disk-app`）信封 + `/ws/recommend/list` 列文件 + `/ws/file/redirect` 302 取直链；须带齐浏览器头。
- **光鸭**：`get_share_access_token` → `get_share_page_files_list` → `get_share_download_url`；免登限 100MB 以内。
- **下载器**：Range 并行分片，直写最终文件（不用 .part + 改名），每段失败重试 3 次，单段 75 秒无响应即超时，最后校验文件大小；失败时删掉未完成的文件。
