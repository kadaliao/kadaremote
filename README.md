<p align="center"><img src="docs/icon.png" width="112" height="112" alt="KadaRemote 图标"></p>
<h1 align="center">KadaRemote</h1>
<p align="center">原生的远程桌面，走 Tailscale 或局域网，在手机上也好用。</p>
<p align="center"><a href="https://kadaliao.github.io/kadaremote/">网站，可以在线试一试</a></p>

<p align="center"><img src="docs/images/hero.webp" width="880" alt="横着拿和竖着拿的 iPhone，都在操作同一台 Mac 的桌面"></p>

Mac 装一个 App，既能被控，也能控制别的 Mac；iPhone、iPad 和 Android 手机、平板是控制端。没有自己的账号系统和中转服务器，画面和操作全程端到端加密。

- **真的是触屏**：点哪里就按哪里，滑动推着内容走，滑块和窗口直接拖，点输入框自动弹键盘。没点准时自动落到旁边的按钮上。
- **横竖都好用**：竖着拿时画面铺满整个手机，左右推着看；横着拿时键盘是半透明的，只占四成高，不挡住大半个画面。
- **虚拟屏幕**：给电脑加一块只有远程看得到的屏幕，默认和电脑原来的分辨率一样，也可以自己选大小，可以代替原来的显示器，也可以当扩展屏。断开后自动移除。
- **隐私屏**：远程操作时电脑自己的显示器是黑的，旁边的人看不到。断开时自动锁定电脑。
- **远程终端**：不进桌面，直接打开电脑的命令行。切到别的 App、断网，甚至电脑上的 KadaRemote 退出或更新，命令照样在电脑上跑，回来接着看。
- **端口映射**：另一台 Mac 上的开发服务一启动，在自己的 Mac 上打开 `localhost` 就能用，不用敲 `ssh -L`。
- **悬浮球**：直接显示延迟，以及现在是直连还是中转，点开是控制中心，键盘、调度中心、画质、文件都在里面。
- **三种键盘**：系统输入法（支持中文组字）、快捷键、完整的电脑键盘。
- **差网络也清楚**：丢的包先用冗余补，补不上再重传，不靠降画质硬扛。
- **文件传输**：下载前先看预览图，认准了再下；进度、速度和剩余时间就在文件那一行，下完直接打开。
- 还有声音、剪贴板同步、多显示器和自动重连。

<table>
  <tr>
    <td align="center"><img src="docs/images/device.webp" width="200" alt="设备页：桌面缩略图、文件传输、终端、观看模式、虚拟屏幕、隐私屏和快速启动"></td>
    <td align="center"><img src="docs/images/upright.webp" width="200" alt="竖着拿时，电脑画面铺满手机的高度"></td>
    <td align="center"><img src="docs/images/panel.webp" width="200" alt="从悬浮球打开的控制中心"></td>
    <td align="center"><img src="docs/images/files.webp" width="200" alt="在手机上浏览电脑的下载文件夹"></td>
  </tr>
  <tr>
    <td align="center">设备页</td>
    <td align="center">竖着拿，左右推着看</td>
    <td align="center">控制中心</td>
    <td align="center">从电脑下载文件</td>
  </tr>
</table>

<p align="center"><img src="docs/images/keyboards.webp" width="820" alt="三种键盘：半透明的电脑键盘、快捷键、系统输入法"></p>
<p align="center">三种键盘：完整的电脑键盘、快捷键、系统输入法</p>

Mac 控制另一台 Mac 时，对方的桌面就是一个普通窗口：

<p align="center"><img src="docs/images/mac-to-mac.webp" width="820" alt="Mac 上的远程桌面窗口，标题栏里显示连接方式、延迟和帧率"></p>

截图里的桌面、文件和设备都是演示用的。

## 安装

**Mac**（macOS 15 起，Apple 芯片和 Intel 都支持）：从 [Releases](https://github.com/kadaliao/kadaremote/releases/latest) 下载 dmg，把 KadaRemote 拖进“应用程序”。也可以用 Homebrew：`brew install --cask kadaliao/tap/kadaremote`。

**iPhone / iPad**（iOS 18 起）：还没有上架，要用 Xcode 自己装，见下面的[构建](#构建)。

**Android**（Android 10 起，手机和平板）：测试版。在手机上从 [Releases](https://github.com/kadaliao/kadaremote/releases/latest) 下载 apk，打开就能安装，系统会先问是否允许浏览器安装应用。以后的新版直接覆盖安装，配对过的电脑还在。

## 用起来

1. 在被控的 Mac 上打开 KadaRemote，按“本机”页的提示打开“录屏与系统录音”和“辅助功能”两个权限。
2. 在手机上打开 KadaRemote，扫“本机”页的二维码。
3. 点设备，再点“进入桌面”。

<p align="center"><img src="docs/images/this-mac.webp" width="720" alt="Mac 上的“本机”页：远程控制开关、配对二维码和配对码、可以直接连接的设备"></p>

电脑锁屏时也能连上，看到的是锁屏界面。电脑重启后要先在本机登录一次，才能再远程连上。

KadaRemote 万一崩溃，几秒后会自己重新打开，手机随后接回来。只有开着“允许远程控制这台 Mac”时才这样；从菜单里退出，它就不会再打开。

## 直连还是中转

跨网络时由 Tailscale 打洞。打通了是直连，延迟最低；打不通时 Tailscale 会改走中转，延迟高一些，但照样能用。
悬浮球上会写着“直连”“中转”或“局域网”，控制中心和“连接信息”里有详细说明。

## 隐私屏

在设备页点“隐私屏”再进入桌面，或者进去以后在控制中心里打开。电脑自己的显示器会全黑，只写着“这台 Mac 正在被远程使用”。

<p align="center"><img src="docs/images/privacy.webp" width="820" alt="电脑的显示器是黑的，手机上照常看到桌面"></p>

- 断开时先锁定电脑，再恢复显示。可以在控制中心里关掉“断开后锁定电脑”。
- 网络意外断开时，会先黑着等 60 秒；没有重新连上，就锁定电脑。
- KadaRemote 自己退出时（不管是正常退出还是出错），黑屏会跟着消失，电脑随即自动锁定。关掉“断开后锁定电脑”就不锁。
- 人在电脑前想拿回来：连按三下 Esc，电脑会锁定并结束隐私屏。
- 它只挡住画面，不挡键盘和鼠标。

## 远程终端

先在被控的 Mac 上打开 KadaRemote，在“本机”页里打开“允许打开终端”，然后在手机的设备页点“终端”，输入这台 Mac 的登录密码。这个开关默认是关的，因为终端在锁屏时也能用。

<p align="center"><img src="docs/images/terminal.webp" width="820" alt="手机竖着和横着使用远程终端，键盘上方有 esc、tab、ctrl 和方向键"></p>

- 每次打开都要输密码，由电脑核对，手机不保存。切到别的 App、断网重连不用再输。连续输错 5 次要等 1 分钟，再错等得更久。
- 用的是你自己的登录 shell，和在“终端”App 里一样。不需要录屏和辅助功能权限。
- 键盘上面有 esc、tab、ctrl、方向键和常用符号，左右滑动能看到更多。长按画面可以选择和复制，粘贴在右上角的菜单里。
- 点“完成”只是离开，里面的命令继续运行，再点“终端”、输入密码就能接上。
- Mac 上的 KadaRemote 退出、更新或者崩溃，命令也不会停。它重新打开后，手机会自己接回来。
- 会让终端结束的有：你自己结束它，注销或重启电脑，关掉远程控制或“允许打开终端”，移除那台设备。里面没有命令在跑、一天没人回来，也会自动结束。
- 每台设备在一台电脑上有一个终端，别的设备看不到。要同时开几个，可以在里面用 tmux。
- 正在使用的终端会列在“本机”页和菜单栏里，可以在那里结束。
- 命令第一次访问“桌面”“文稿”这类文件夹时，系统会在电脑屏幕上问是否允许 KadaRemote 访问，要进桌面点一下。

## 端口映射

用一台 Mac 控制另一台时，可以把对方的端口映射到自己的 `localhost`，只监听 `127.0.0.1` 的服务也行。

1. 在被控的 Mac 上打开 KadaRemote，在“本机”页里打开“允许端口映射”。这个开关默认是关的。
2. 在自己的 Mac 上打开那台电脑的页面，点“端口映射”，打开“自动映射正在运行的开发服务”。

之后就不用管了：对方启动一个服务，几秒内 `localhost` 上就有同一个端口，服务停了就撤掉。关掉窗口、断网重连、重新打开 KadaRemote 都会自动接上。菜单栏里列着所有映射过来的端口，可以直接在浏览器中打开。

- 自动映射的是在某个文件夹里启动的程序，以及 Docker 和 OrbStack 的容器。系统服务、开机自启的后台服务、其他 App 和随机端口不会自动映射，但都列在下面，可以单独打开；也可以直接输入端口号。
- 自己的 Mac 上已经有程序用着同一个端口时，会换一个好记的号码，例如 5173 换成 15173。1024 以下的端口也要换，例如 80 换成 8080。
- 映射过来的端口只有自己这台 Mac 能打开，局域网里的其他设备打不开。
- 只支持 TCP。手机上还没有这个功能。
- 允许以后，“本机”页里列出的设备在锁屏时也能连这些端口，不用输密码。没有密码的数据库、调试端口都能直接用，所以只在需要的电脑上打开。

## 谁能连上

Mac App 打开后默认允许被控，这些都能在“本机”页改：

- 新设备要输入 8 位配对码。配对码 10 分钟换一次，用过就作废，连错 5 次会停一分钟。
- **登录同一个 Tailscale 账号的设备不用配对码。** 和别人共用一个账号时，请关掉这一项。
- 局域网里的设备可以来配对。关掉后只接受 Tailscale 连接。

## 目前的状态

还在早期。整套流程在 Mac mini 和 iPhone 模拟器之间自动测过，真 iPhone 也能经局域网和 Tailscale 直连用起来。下面这些还没有充分验证：

- 笔记本自带屏幕上的虚拟屏幕和隐私屏
- 网络账户、公司统一管理的 Mac 上，打开终端时的密码核对
- 经 Tailscale 中转时的体验
- 从 iPhone 发送文件、小窗、远程开机

Android 版是新写的，照着 iPhone 版的功能做，目前只在模拟器里试过，还没有在真手机上用过。这些要等真机验证：

- 解码延迟和声音
- 各家输入法的中文组字，外接键盘和触控板
- 隐私屏、虚拟屏幕、远程开机

有些 App 不提供控件信息（例如微信和一部分 Electron 应用），在里面点哪算哪，键盘可能不会自动弹出，可以从悬浮球里打开。

遇到问题请提 [issue](https://github.com/kadaliao/kadaremote/issues)。

## 构建

需要 Xcode 27 和 `brew install xcodegen`。

| 命令 | 作用 |
|---|---|
| `make ios DEVICE=<UDID>` | 装到连着的 iPhone |
| `make mac` | Mac App，在 `build/KadaRemote.app` |
| `make test` | 单元测试 |
| `make ui-test SIM=<UDID>` | 在模拟器里走一遍配对、桌面、手势、键盘、旋转和文件 |
| `make android` | Android 安装包，在 `build/KadaRemote.apk` |
| `make android-install` | 装到用 USB 连着的 Android 手机 |
| `make android-test` | Android 版的单元测试，再连一个真的被控端走一遍配对、桌面、终端和文件 |
| `make host` | 命令行工具 `kadactl` |
| `make release` | 签名、公证、打包 |

装到自己的手机前，把 `project.yml` 里的 `DEVELOPMENT_TEAM` 和 `PRODUCT_BUNDLE_IDENTIFIER` 换成你自己的。

Android 版需要 JDK 17 以上和 Android SDK（装 Android Studio 就都有），不需要 Xcode。`make android` 默认用本机的调试证书签名，自己装没有问题；
要分发给别人，在 `Apps/Android/keystore.properties` 里写上 `storeFile`、`storePassword`、`keyAlias`、`keyPassword`，就会改用你的证书。
签名密钥和发版步骤见 [docs/android-release.md](docs/android-release.md)。

`make mac` 默认用 Developer ID 证书签名，没有证书就用 `make mac SIGN=-`，代价是每次重新构建后要重新授予系统权限。
在 Xcode 里直接构建时，会问是否信任 SwiftTerm 的构建插件，它只用来记录版本号。
通过 ssh 签名时钥匙串是锁着的，会报 `errSecInternalComponent`，请在本机终端里运行。

`kadactl` 可以不开界面当被控端，也能测连接质量：

```
kadactl host                                    # 当被控端，加 --terminal 允许打开终端
kadactl probe 100.64.0.2 --code K7PM2QXR        # 连过去，显示帧率、延迟、丢包
kadactl probe 100.64.0.2 --loss 15              # 模拟 15% 丢包
kadactl ports 100.64.0.2                        # 把对方的开发服务映射到本机的 localhost，被控端要加 --ports
kadactl status                                  # 显示器、权限、Tailscale 状态
kadactl touch 400 300                           # 看手指点在这里会按到什么，只看不点
```

设计和取舍见 [docs/design.md](docs/design.md)。虚拟屏幕用到了 macOS 的私有接口 `CGVirtualDisplay`，系统更新后有可能失效。

## 许可证

[MIT](LICENSE)

终端的显示和按键用的是 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)（MIT），Android 版用的是 [Termux](https://github.com/termux/termux-app) 的终端库（Apache 2.0），许可证见 [docs/third-party.md](docs/third-party.md)。
