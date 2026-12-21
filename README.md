# 3uFPSync-iOS

<p align="center">
  <img src="docs/icon.png" width="160" alt="3uFPSync-iOS">
</p>

简体中文 | [English](README.en.md)

## 这个 App 能做什么

- **无线配对**：iOS 27 上可以直接在手机里和自己配对，配对码会显示在 App 和灵动岛；也可以导入电脑生成的远程配对文件。
- **内置回环**：App 自带一个回环隧道，不装 LocalDevVPN、StikDebug 这些外部 App 也能连上本机服务（想用外部回环也仍然可以）。
- **3u 授权**：点一下安装或「重新授权」，App 会自动和 3u 服务器完成授权同步，把 3u 的 FairPlay 授权写进这台手机，让手机认得下面说的 3u 加密 App。设备已经授权过时，安装其它 3u 加密 IPA 会自动跳过在线授权，直接用本机已授权安装；如果设备授权失效，会自动重新授权并重试。
- **一键安装 LocalDevVPN**：App 里已经带了一个处理好的 LocalDevVPN 安装包；手机上已经有 LocalDevVPN 时会自动跳过，不会重复装。
- **安装 3uTools 下载的加密 IPA**：在「安装」页选择从 3uTools 下载的加密 IPA，App 会自动处理并安装（前提是包的 SINF 能用 3u/c1f2 凭证解开且格式兼容；上游只实测过 LocalDevVPN 样本，其它 App 未逐个验证）。支持一次选多个、记住已导入的 IPA、勾选多个一起批量安装。
- **从其它 App 打开 IPA**：使用系统「打开方式 / 分享到 3uFPSync-iOS」文档类型（IPA 的 UTI 是 `com.apple.itunes.ipa`，`LSSupportsOpeningDocumentsInPlace=false`）；在文件 App、QQ 等里面点 3uFPSync-iOS 会直接打开主 App 并自动导入、选中 IPA，不需要分享扩展或 App Group。
- **隧道状态检测**：安装页顶部显示当前隧道是否可用，内置回环和 LocalDevVPN 等外部回环都算，不限定只能用内置回环。检测分两步：先看一个没人监听的对照端口（65432）会不会回 RST——这证明包真的反射到了本机；再连远程配对端口（优先用 Bonjour 广播的实际端口，iOS 每次重启可能换）。代理类 VPN 把 SYN 吞掉后对照端口不会回 RST，所以不会被误判成已连接；回环通但服务没起来时则显示「隧道已连接 · 服务未就绪」。
- **多语言**：默认跟随系统语言，也可以在「设置 → 语言」手动选择 简体中文 / 繁體中文 / English / 日本語 / 한국어 / Español。

## 哪些 IPA 能装，哪些不能

**能装：**
- 从 **3uTools 下载的加密 IPA**（包里有 `SC_Info/*.sinf`，且 `priv` 能用 3u 的 c1f2 凭证解开、SINF 格式兼容标准布局）。选了之后 App 会自动处理并安装。
- **其他账号凭证加密的 App Store 原包**：在「设置 → 源凭证」填入原账号的 32 位十六进制 FairPlay 凭证后，App 会先尝试 c1f2 解密，失败再用源凭证解开 `priv`，然后统一用 c1f2 重包；原包仍需未改动且 SINF 格式兼容。
- App 内置的 LocalDevVPN（已经提前处理好了，也是上游验证过的样本）。

> 说明：上游 3uFPSync 只发布并实测了 LocalDevVPN 这一个重新个性化样本，没有通用重打包工具；我们按同样的方法实现了自动处理。不同 App 的 SINF 版本、扩展结构可能不同，遇到不兼容会直接提示并拒绝安装，因此不能保证“所有 3uTools 的包都一定成功”。

**不能装：**
- 自己用 Apple ID 从 App Store 下载的原始加密 IPA —— 没有在「设置 → 源凭证」填入该账号的凭证时解不开，会提示「该 IPA 的 SINF 不是 c1f2 凭证加密」。
- 已经解密、没有 `SC_Info/*.sinf` 的 IPA。
- 太老或和这台手机不兼容的 App（可能装得上但打不开）。

**为什么？** 3u 授权写进手机的钥匙（keybag 条目）对应的是 c1f2 凭证。只有用 c1f2 加密的包，App 才能把它改成和这把钥匙匹配的格式；别的账号加密的包没有原始钥匙，改不了。

## 关于源凭证

- 源凭证是 **Apple ID 级别的 FairPlay 账号凭证**（16 字节，32 位十六进制），不是设备 UDID、设备密钥，也不是 Apple ID 密码。
- 只要另一台越狱设备登录的是**下载这个 IPA 的同一个 Apple ID**，从它导出的原始凭证也可以用；App 只认这 32 位十六进制，不关心从哪台设备导出。
- 不同 Apple ID 设备导出的凭证解不开这个 IPA，会提示「该 IPA 的 SINF 无法用提供的原始凭证解密（凭证错误或不是对应账号的包）」。
- 必须是工具导出的**原始 16 字节凭证**（32 位 hex，或 `credential.bin` 转 hex）；设备绑定的加密 blob、Apple ID 密码或其它 key 都不行。
- 凭证只保存在本机 Keychain，不上传服务器。

## 怎么用

1. 打开 3uFPSync-iOS，在「设置」里完成配对（iOS 27 推荐直接用无线配对）。
2. 在「安装」页打开「内置回环」（如果已经在用外部回环 App，也可以直接用外部回环）。
3. 要装 LocalDevVPN 就点「安装 LocalDevVPN」；要装别的 3u 加密 IPA 就点「选择 IPA 文件」（可多选，也可以从其它 App 用「打开方式」直接打开 IPA），在已导入列表里勾选要装的 IPA，再点「安装 IPA」；多个 IPA 会依次批量安装。
4. 安装过程中可以看到每个阶段的进度；失败时会显示具体原因，日志在「设置 → 安装日志」里。

## 授权会一直有效吗

- 授权写入后，**普通重启、系统更新、卸载重装 App 都不会丢**。
- 只有 **抹掉手机、恢复出厂、恢复系统备份** 会清掉授权；之后到「设置 → 设备授权 → 重新授权」点一下即可。
- 「设置 → 设备授权」里也能看到当前授权状态和上次授权时间。

## 已知限制

- 安装需要**远程配对记录**（无线配对或导入远程配对文件）；传统 lockdown 配对文件只能读信息，不能完成安装。
- 支持 `priv` 能用 **c1f2 凭证**或**设置里填入的源凭证**解开、SINF 格式兼容的加密 IPA；3uTools 下载的常规包属于前一类，但不同 App 的 SINF 可能存在版本/结构差异，未逐个验证。未提供对应源凭证的原包、已解密包、SINF 格式特殊或解不开的包不行。
- 需要 3u 服务（`a2-s.3u.com`）可用，并且设备已经完成授权。
- 内置回环第一次打开时要在系统弹窗里允许 VPN 配置；重新签名 IPA 时必须带上后面说的 entitlements。
- 安装时如果手机上正在运行内置回环 VPN，请先关掉再装新版本 App。

## iOS 16.4 分支

`ios16.4` 分支把最低系统要求从 iOS 17 降到 **iOS 16.4**，功能与 `main` 一致，只是把 iOS 17 才有的系统 API 换成了 16.4 可用的写法：

- `project.yml` 的 `deploymentTarget` 与 `IPHONEOS_DEPLOYMENT_TARGET` 改为 `16.4`（三个 target 一起降）。
- `.sensoryFeedback(_:trigger:)`（iOS 17）改为 UIKit 反馈生成器，封装在 `FPSync/Compatibility.swift` 的 `hapticFeedback(_:trigger:)`。
- `ContentUnavailableView`（iOS 17）改为等价的 `EmptyStateView`。
- `.smooth(duration:)` 动画（iOS 17）改为 `.easeInOut(duration:)`。
- `.onChange(of:)` 的两参数闭包（iOS 17）改为单参数形式；`.topBarTrailing`（iOS 17）改为 `.navigationBarTrailing`。
- 「设置 → 关于」里的系统要求文案改为 iOS 16.4。
- 新增「设置 → 诊断 → 隧道诊断」：分别测回环对照端口、lockdown、远程配对端口、本机 127.0.0.1 与 Bonjour 广播，直接给出结论，结果可一键复制。

用法上的差别只有一处：

- **无线自助配对仍然只支持 iOS 27**，这是系统机制决定的，不是 API 取舍。iOS 16.4 上请在电脑上生成远程配对文件，再用「设置 → 配对 → 导入配对文件」。
- 灵动岛 / 锁屏 PIN 走 Live Activity，iOS 16.1 起就支持，16.4 上正常显示。
- 内置回环、3u 授权、加密 IPA 安装与签名要求跟 `main` 完全一致；CI 仍产出未签名 IPA。

## 签名注意

CI 构建的是**未签名** IPA，重新签名时必须注入：

- 主 App `FPSync.app`：`Support/FPSync.entitlements`
- 回环扩展 `PlugIns/FPSyncTunnel.appex`：`Support/FPSyncTunnel.entitlements`（与主 App 同一 Team ID / 描述文件）

内置回环需要签名里带 `com.apple.developer.networking.networkextension`（packet-tunnel-provider）和 `com.apple.developer.networking.vpn.api`（allow-vpn）权限；没有这些权限时关掉内置回环、改用外部回环即可。从其它 App 打开 IPA 走系统文档类型（`com.apple.itunes.ipa`），不需要 App Group，也不需要分享扩展。

## 目录

- `FPSync/`：安装流程与界面
- `FPSync/IPA/`：IPA 里的 SINF 改写与 ZIP 重写
- `Shared/`：协议与共享模型
- `FPSyncTunnel/`：内置回环扩展
- `FPSyncWidgets/`：无线配对 PIN 的灵动岛扩展
- `Tests/ProtocolTests/`、`Tests/IPATests/`：协议与 IPA 处理的测试
- `Resources/`：内置 `LocalDevVPN_1.3.0.c1f2.ipa`

## 构建

GitHub Actions 固定使用 Xcode 27，先跑协议测试和 IPA 测试，再构建未签名 IPA 并上传 artifact，不发布发行版。Xcode 工程由 XcodeGen 2.49.1 从 `project.yml` 生成。

底层设备通信使用 [jkcoxson/idevice](https://github.com/jkcoxson/idevice) 的 FFI（MIT）；SINF 格式参考 [fairplay-decrypt](https://github.com/EthanArbuckle/fairplay-decrypt) 和 [fairplay-scinfo](https://github.com/vnc0/fairplay-scinfo)。

## 致谢

协议研究来自 [khanhduytran0/3uFPSync](https://github.com/khanhduytran0/3uFPSync)（MIT）；内置的 LocalDevVPN IPA 来自该仓库。

## 许可

MIT。见 [LICENSE](LICENSE)。
