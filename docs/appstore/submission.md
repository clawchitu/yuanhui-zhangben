# App Store 上架材料（S30）

plan-v2 §8 S30 / §10 的产出：商店文案、审核说明、Unlisted 申请、隐私标签答案、年龄分级、截图规格和提交前清单。2026-12-09 定稿（任务 s60），提交前要负责人逐项确认；本文件只是材料，不代表已经填进 App Store Connect。
- 截图：`docs/screenshots/appstore/`（6.9 寸一套；6.3、6.5 寸用 `ios/scripts/store-shots.sh` 在对应模拟器上重截）。
- Review Notes 的步骤（除了「新商品」要用相机，提审前真机扫一次，见第 8 节第 8 步）由 `StoreShotsUITests/testReviewWalkthrough` 从首页逐个点进去走过、带断言（`TEST=testReviewWalkthrough ios/scripts/store-shots.sh <UDID> <目录>`）；改了那几步的界面或文字要同步改这里。
- 隐私标签答案和 `ios/App/Resources/PrivacyInfo.xcprivacy`、`deploy/site/privacy.html` 一致，`S30Tests` 钉住清单内容，`deploy/test/deploy.test.sh` 钉住隐私政策里的相关措辞。
- 文中「强哥」= 负责人 Haoqiang，「我」= Chitu/Tomo。

## 1. 盘点：已有 / 缺 / 要网页登录

查法：ASC API 只读 GET（app 6837138425），2026-12-09。苹果文档依据见表后。

| 项目 | 现在 ASC 里 | 缺什么 | API 能填？ |
|---|---|---|---|
| App 名称（zh-Hans） | 元辉账本 ✅ | — | 能（appInfoLocalizations） |
| 副标题 | 空 | 填 | 能 |
| 隐私政策网址 | 空 | 填 https://yuanhuishop.cn/privacy | 能（appInfoLocalizations.privacyPolicyUrl） |
| 类别 | 空 | 主类别「商务」 | 能（appInfos 关系 primaryCategory） |
| 版本 1.0：简介、关键词、宣传文本、技术支持网址、营销网址 | 全空 | 填 | 能（appStoreVersionLocalizations） |
| 版权 | 空 | 填 | 能（appStoreVersions.copyright） |
| 发布方式 | 「过审后自动发布」 | **改成手动发布**（见第 5 节） | 能（appStoreVersions.releaseType） |
| 构建 | 没选；ASC 里 6 个构建都是 Beta 配置（最新 12081025） | 传一个 Release 构建并选上 | 选构建能；传构建用 xcodebuild |
| 截图 | 没有 | 6.9 寸一套（另备 6.3、6.5） | 能（appScreenshotSets / appScreenshots） |
| 年龄分级问卷 | 全空 | 按第 6 节答 | 能（ageRatingDeclarations） |
| 价格 | 没设（基准国家是默认的美国） | 免费 | 能（appPriceSchedules） |
| 销售范围 | 没设 | 只选中国大陆 | 能（appAvailabilities v2） |
| 审核信息（联系人、演示账号、备注） | 全空 | 按第 4 节填 | 能（appStoreReviewDetails） |
| 审核附件（条码页） | 没有 | 传条码页 PDF | 能（appStoreReviewAttachments：先 POST 预约、按返回的上传地址传文件、再 PATCH 标「已上传」；网页上是「App 审核信息」里的「附件」） |
| 内容版权声明 | 空 | 待负责人定（商品图来自快鸟条码库，条款见 docs/image-rights.md） | 能（apps.contentRightsDeclaration） |
| 出口合规 | 每个构建传完都用 API 标了「不含非豁免加密」 | 本次 PR 把它写进 Info.plist，以后不用再标 | — |
| **App 隐私标签** | 没填 | 按第 3 节填并「发布」 | **不能，只能网页**：苹果 Help「Manage app privacy」只有网页步骤（侧栏 App Privacy → 填 → Publish），API 索引里没有任何隐私问卷资源 |
| **中国大陆 ICP 备案号** | 没填 | 填 苏ICP备2026094233号-2A | **不能，只能网页**：API 的 apps / appInfos 都没有这一栏；苹果 2026-11-16 起把「ICP 等许可」从 App 信息页挪到新的 **「App 合规」（App Compliance）页**。不填的话状态是「ICP Filing Number Missing」，App 在中国大陆不可用——这个 App 只上中国区，等于上不了 |
| **Unlisted 申请** | — | 提交审核后当天交 | **不能，只能网页**：表单在 developer.apple.com/contact/request/unlisted-app/，要 Apple ID 登录 |

结论：主会话之前说的「隐私标签、Unlisted 申请表、中国区备案号这三样要网页登录」**成立**，而且只有这三样。另外两件「网页更顺手」但 API 也能做：填文案、传截图。强哥如果反正要登录，可以顺手一起填；也可以给我一次性的写权限（主会话明确通知），由我用 API 填好，强哥只登录做那三样。

依据（苹果官方）：
- 隐私标签：developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy
- Unlisted：developer.apple.com/support/unlisted-app-distribution/ ——「App 必须已经上架，或已准备好最终发布并已提交审核；在 Review Notes 写明……」「App 没提交审核、或处于测试/预发布状态的申请会被拒」；批准后「定价与销售范围」里的分发方式会变成 Unlisted App。
- ICP：App Store Connect Help 发布说明（2026-11-16，ICP 等许可移到 App Compliance 页）；「App 与提交状态」页的「ICP Filing Number Missing」。
- 其余各项的 API 资源：developer.apple.com/documentation/appstoreconnectapi（AppInfoLocalization、AppStoreVersionLocalization、AgeRatingDeclaration、AppStoreReviewDetail、appPriceSchedules、appAvailabilities v2、reviewSubmissions）。

---

## 2. 商店文案（zh-Hans，可直接复制）

**App 名称**（30 字以内，必须和 App 备案逐字一致）
```
元辉账本
```

**副标题**（30 字以内）
```
门店自用的扫码记账
```

**宣传文本**（170 字以内）
```
店里自己用的记账工具：顾客买东西扫一下就记一笔，进货、库存、盘点、快过期提醒和每天的账都在手机上。账号由门店开通，不开放注册；登录页点「看看演示」可以先看看。
```

**关键词**（100 字节以内，现 75 字节；App 名里的字不用重复）
```
记账,进销存,扫码,库存,盘点,进货,条码,小店,门店,扫码枪
```

**简介**
```
元辉账本是一家小店自己用的扫码记账工具。账号由门店开通，不开放注册。没有账号也可以在登录页点「看看演示」，进一家用假数据的演示小店看看怎么用。

能做什么
· 卖出：用手机相机或蓝牙扫码枪扫商品条码，记一笔卖出；扫不出可以手输条码或按名称找。可以抹零、改总价，记错了能撤销。
· 进货：扫一下送来的货，整箱的码按整箱算，记下数量和进价。
· 商品：扫到店里没有的条码时登记新商品；改售价、补进价、改记错的进价。
· 库存和提醒：卖出、进货自动加减库存；快没货、快过期的商品会提醒。
· 盘点：扫一个商品，数一数货架上有几个，账上的数跟着改。
· 看账：今天和本月卖了多少、赚了多少，卖得最好的商品，每一笔记的账。
· 换购：收了换购的钱，单独记一笔。
· 几台手机一起用：家里人的手机扫一下已登录手机上的码就能登录；收银员手机只能卖出，看不到进价。
· 没网也能记卖出和进货，联网后自动传上去。
· 大字模式：字更大，看得更清楚。

说明
· 只记账，不收款，不涉及任何支付。
· 没有广告，没有第三方统计。
· 可以在 App 里注销账号：更多 → 账号与密码 → 注销账号。
```

**技术支持网址**：`https://yuanhuishop.cn/support`（线上已核对：有电话、邮箱、地址）
**营销网址**：留空（选填；根域名首页是店的介绍页，和商店页没关系。首页原来写着「经营烟酒」，PR #116 已按 Fable 建议改成只介绍 App，店名照营业执照保留）
**隐私政策网址**：`https://yuanhuishop.cn/privacy`
**版权**：`2026 Haoqiang Lyu`（商店上显示的卖家是强哥个人；待负责人确认）
**类别**：主类别「商务」，副类别不填（「财务」容易被当成金融类 App 追问资质）

文案原则：只写现在有的功能（逐条对过代码和截图；Review Notes 的步骤都在模拟器上用演示小店从首页点进去实际走过一遍（testReviewWalkthrough），只有要相机的「新商品」留到真机）；不出现「烟」「酒」；第一段就说清楚「门店自用、账号由门店开通」。

---

## 3. 隐私

### 3.1 App 实际做了什么（对照代码，main 0f8c7eb）

| 能力 | 代码里的行为 | 离开手机吗 |
|---|---|---|
| 相机 | 扫商品条码、扫登录二维码（AVFoundation，画面只在本机识别）；「拍一张」给商品配图 | 扫码画面不上传；拍的那一张作商品图上传 |
| 相册 | 「从相册选」用系统 PhotosPicker（不要相册权限，App 只拿到选中的那张） | 选中的那张作商品图上传 |
| 商品图上传 | 本机重画、压缩成 JPEG 再传（重画会去掉 EXIF/位置） | 上传到自己的服务器（阿里云上海 OSS） |
| 账号 | 门店开通的用户名 + 密码登录；扫家里人手机上的码登录；正式店的用户名就是一个手机号 | 用户名上传；密码只在服务器存哈希 |
| 设备 | 每次登录随机生成设备编号、手机名字（如「柜台手机」）、家用/收银员、App 构建号 | 上传，用于「已登录的手机」 |
| 经营数据 | 商品、价格、进价、库存、卖出、进货、盘点、换购、营收和利润报表 | 同步到服务器 |
| 本机存储 | SQLite 本地账本、UserDefaults 设置、钥匙串存登录令牌 | — |
| 第三方 | 没有任何第三方 SDK（只有开源数据库 GRDB）；没有统计、广告、崩溃收集 | — |
| 条码查名称 | 由服务器（不是手机）向阿里云云市场条码服务查，只发条码数字 | 条码数字（服务器发） |
| 服务器日志 | Caddy/api 访问日志（IP、时间、接口），Docker 日志按 20MB×5 滚动覆盖 | — |

### 3.2 App 隐私标签怎么填（网页：App 隐私 → 开始）

「是否收集数据」选**是**。下面六类，每一类都选：**与用户身份关联 = 是**；**用于追踪 = 否**；**用途 = App 功能**（只勾这一个）。

| 苹果的分类 → 数据类型 | 对应的数据 |
|---|---|
| 联系信息 → 电话号码 | 账号用户名可能是手机号（正式店就是） |
| 标识符 → 用户 ID | 账号用户名、账号内部编号 |
| 标识符 → 设备 ID | 登录时随机生成的设备编号（保守申报；不是 IDFA） |
| 财务信息 → 其他财务信息 | 店里的营收、利润、进价 |
| 用户内容 → 照片或视频 | 用户主动给商品拍或选的那张图 |
| 用户内容 → 其他用户内容 | 商品名称、条码、价格、库存、卖出/进货/盘点记录 |

其余全部不选（位置、通讯录、浏览/搜索记录、诊断、使用数据、健康、敏感信息等）。追踪：**否**。
仓库同步加了 `PrivacyInfo.xcprivacy`（同样六类 + 三个「需声明原因的 API」：UserDefaults CA92.1、系统开机时间 35F9.1、文件时间戳 C617.1），有单元测试钉住和标签一致。

### 3.3 隐私政策（yuanhuishop.cn/privacy）对照结果

大体和代码一致（运营者、收集项、相机/相册、不追踪无第三方、存上海、保留与注销期限都对）。不一致的三处，已在 PR 里改（合并后要随下一次发布上线，见第 8 节）：
1. 写着「不收集……手机号」，但正式店的账号名就是手机号 → 改成「用户名由门店自己定，可以是手机号；除用户名以外不另外收集手机号」（中英文都改）。
2. 写着「导出全部数据……可以在 App 里操作」，App 里其实没有导出入口 → 改成「改密码、注销在 App 里；导出全部数据、更正账号信息请联系我们」。
3. 更新日期改成 2026-12-09。

### 3.4 Info.plist

- 相机用途说明：「扫商品条码、扫登录码、给商品拍照要用相机」——和实际用途一致，✅。
- 没有相册权限说明——对的，PhotosPicker 不需要。
- `ITSAppUsesNonExemptEncryption`：**原来没有**（每次传完靠 API 手动标）→ PR 里加成 NO（只用系统 HTTPS）。
- 显示名「元辉账本」和备案一致；登录页、设置页底部显示 App 备案号 苏ICP备2026094233号-2A ✅。

---

## 4. 审核信息

**登录信息**：需要登录 = 是；用户名 `appreview`；密码在这台 Mac 的钥匙串，服务名 `yuanhui-review-account`、账户 `appreview`（14 位字母数字，2026-12-09 建号时随机生成；不写进任何文件，填 ASC 那一步再从钥匙串取：`security find-generic-password -s yuanhui-review-account -w`）
**联系人**：姓＿＿ 名＿＿ 电话＿＿＿＿ 邮箱＿＿＿＿（强哥填；苹果审核员会打这个电话）
**附件**：传条码页 PDF（2 页 A4；12/9 的成品 `审核条码.pdf` 在负责人那份材料的附件里，没进仓库，由同一份演示种子生成；yuanhuishop.cn/review-barcodes 上有其中 15 个主要的码）。苹果支持审核附件，API 也能传（`appStoreReviewAttachments`，挂在 appStoreReviewDetail 下：POST 预约 → 上传 → PATCH 标已上传；已对照苹果 API 文档），网页上在版本页「App 审核信息」→「附件」。授权书按 11/20 的决定不放，被要求了再补。

条码页内容（从 `server/src/demo/seed.ts` 和 `catalog.ts` 生成，和审核员会看到的演示店一一对应）：
- 第 1 页 + 第 2 页上半「店里已有的商品」：32 个码（种子里的商品全放了），每个码下面写商品名和售价。其中 `2100000090013` 是可乐整箱码（1 箱 = 24 罐，¥66.00/箱），`2100000090020` 是收银员临时登记、待确认的散装辣条。12/9 强哥定了「烟酒、打火机删掉」：种子里原来的「一次性打火机」换成了「垃圾袋 30只」（同一个码 `2100000000289`，别的码都不动），接着强哥回「都改」，所有品牌名改成带规格的通用名（「可乐 330ml」「矿泉水 550ml」「薯片 75g」……；中华牙膏也就成了「牙膏 120g」）。码一个都没变。
- 第 2 页下半「店里还没有的商品」：6 个演示码 `2000000000015`…`2000000000060`，扫了进「登记新商品」，名称由服务器的演示目录填好。
- 页头中英文写着：用审核号或「看看演示」进演示小店；卖出/进货页可以扫，也可以点「手输条码」输数字；换购不用扫码；新商品只能扫码登记。
- 走哪几个码：**卖出** 扫或手输 `2100000000036`（矿泉水 550ml ¥2.00）、`2100000000111`（红烧牛肉面 桶装 ¥4.50），共 ¥6.50；**进货** 扫或手输整箱码 `2100000090013` → 进了几箱、每箱进价 → 确认入库；**换购** 不用条码，首页「换购」→ 输收了多少钱 → 「记一笔」；**新商品** 用相机扫 `2000000000015`（手输只找店里已有的商品，输新码时「就是它，加进去」按不了）。
- 怎么验过的：① 苹果 Vision 识别原图和缩到 1000 像素宽的版本，38 个码全认出、没有多认；② 本机临时库用新种子跑一遍 `create-demo-store`，查出来的 32 个码和条码页完全一致；③ 卖出 / 撤销 / 进货 / 注销入口用模拟器按 Review Notes 自动走了一遍（手输条码那条路）。相机扫纸面这一步模拟器做不了，放在第 8 节第 8 步真机冒烟里。

### 4.1 Review Notes（英文，填进 ASC；约 3,782 字节，上限 4,000；中括号那处填的话控制在 170 字节（约 25 个英文单词）内）

```
WHAT THIS APP IS
Yuanhui Zhangben (元辉账本) is an in-house bookkeeping tool for one small family-run neighbourhood convenience store in Jiangyin, Jiangsu, China (the operator named in our privacy policy). The shop's family members use it on their own phones to record sales, stock-in, inventory counts and daily totals by scanning product barcodes. It is a generic bookkeeping tool: it does not sell, advertise or promote any product, takes no payments, and has no in-app purchases, ads or third-party SDKs. Accounts are created by the shop; there is no public sign-up.
The developer (Haoqiang Lyu, individual account) builds and maintains the app for this shop [RELATIONSHIP]. The shop is the data controller; the app's ICP filing (苏ICP备2026094233号-2A) is in the shop's name.

DISTRIBUTION
The only intended users are this shop's owner, family and cashier. We have submitted this version with the intention of Unlisted App distribution and are filing the Unlisted app request at the same time. The app is offered in China mainland only, in Simplified Chinese.

HOW TO SIGN IN (both open the same demo store, "演示小店", which has sample data only)
1. On the sign-in screen tap "看看演示" (Try the demo). No account needed. This entry is available to every user in the released version and is described in the App Store description.
2. Or sign in with the review account above.
On first sign-in, keep the defaults and tap "好了，开始用" (Start).
The demo store is reset automatically every day at 16:00 Beijing time (08:00 UTC), or an hour later if it is in use.

MAIN FLOWS (no second phone and no physical barcode needed)
- Sell: Home > "卖出" (Sell) > "手输条码" (Enter barcode) under the viewfinder > type 2100000000036 (bottled water) > "就是它，加进去" (Add). Add 2100000000111 (instant noodles) the same way. Tap "收好钱了，记账" (Paid, record it). "抹零 / 改总价" rounds off the total.
- Undo: Home > "记错了" (Made a mistake) on the "刚记的" (Just recorded) card > "整笔都撤销" (Void the whole sale), or Home > "看账" > "记了 N 笔" > "撤销" (Void) on any sale.
- Trade-in (换购, no barcode): Home > "换购" > type the amount received > "记一笔" (Record).
- Stock in: Home > "进货" (Stock in) > "手输条码" > 2100000090013 (a case of 24 cans) > "就是它，加进去" > set "进了几箱" (number of cases) and "每箱进价" (cost per case) > "确认入库" (Confirm).
- New product (needs the camera): in Sell, scan 2000000000015 (page 2 of the attached barcode sheet). The new-product form opens with the name filled in by our server from a built-in demo catalogue. Typed codes only match products already in the store.
- Reports: Home > "看账" (Reports): today / this month, profit, best sellers, low stock. If "today" (Beijing time) is empty, tap "本月" (This month).
- Also: Home > "商品" (Products); "更多" (More) > "快过期的" (Expiring) / "盘点" (Stock count).
- Account deletion: "更多" (More) > "账号与密码" (Account & password) > "注销账号" (Delete account), confirm with the password. You can still sign in and withdraw the request (the daily reset also withdraws it).

CAMERA AND PERMISSIONS
The camera is used only to scan product barcodes and sign-in QR codes, and to take an optional product photo. The attached PDF (main codes also at https://yuanhuishop.cn/review-barcodes) lists every demo barcode with product name and price; scan it on a screen or printed. Every step above except "New product" also works by typing the digits under "手输条码". "从相册选" (Choose from photos) uses the system photo picker; the app does not request photo library access. Bluetooth scanners work in keyboard (HID) mode; no Bluetooth permission is requested.
```

（中括号 [RELATIONSHIP…] 那处：强哥和店是什么关系就照实写一句，不想写就整句删掉。）

### 4.2 给审核员的说明（中文对照，给强哥看，不填进去）

- **这是什么**：江阴一家家庭小店（就是隐私政策里的运营者）自用的记账工具，家里人在自己手机上扫条码记卖出、进货、盘点、每天的账。只是通用记账工具，不卖、不推广任何商品；不收款、无内购、无广告、无第三方 SDK。账号由店里开通，不开放注册。开发者（强哥个人账号）为这家店开发和维护 [关系]；店是数据控制方，App 备案在店名下。
- **分发**：用户只有这家店的老板、家人和收银员。本版本按 Unlisted 分发提交，同时提交 Unlisted 申请。只上中国大陆，只有简体中文。
- **怎么登录**（两种都进同一家只有假数据的「演示小店」）：①登录页点「看看演示」，不用账号；这个入口在正式版里对所有人都在，商店简介里也写了。②用上面的审核账号登录。第一次登录保持默认，点「好了，开始用」。演示店每天北京时间 16:00 自动恢复（正有人用就推后一小时）。
- **主要流程**（不需要第二台手机、不需要实物条码）：卖出（手输 2100000000036、2100000000111 → 收好钱了，记账；抹零）；撤销（首页「记错了」→ 整笔都撤销，或 看账 → 记了 N 笔 → 任一笔的「撤销」）；换购（不用条码：首页「换购」→ 输金额 → 记一笔）；进货（手输 2100000090013 整箱码 → 就是它，加进去 → 进了几箱、每箱进价 → 确认入库）；新商品（要用相机：卖出页对着附件条码页第 2 页扫 2000000000015，自己的服务器查到名称，进登记页；手输只能找店里已有的商品）；看账（今天按北京时间，空的话先卖一笔或点「本月」）；商品、快过期、盘点；注销（更多 → 账号与密码 → 注销账号，注销中仍能登录并撤回，每日恢复也会撤回）。
- **相机和权限**：只用来扫条码、扫登录码、可选的给商品拍照；附件 PDF（主要几个码在 yuanhuishop.cn/review-barcodes 上也有）列了每个演示码的商品名和价格，对着屏幕或打印出来扫都行；除了「新商品」，以上每一步都能在「手输条码」里输数字走通。「从相册选」用系统选图器，不要相册权限；蓝牙扫码枪是键盘模式，不要蓝牙权限。

### 4.3 演示账号：现状和建议的预置内容

- **现状（2026-12-09 18:07 北京时间已建好、已打开，强哥批准）**：线上多了一家「演示小店」（店 id `403d5458-acb8-4bed-900f-f4aea8ae5907`）和审核号 `appreview`；`/v1/config` 里 `demo_login_enabled = true`，登录页有「看看演示」。之前线上只有「联调测试店甲」和元辉正式店，这两家的数据前后逐表核对没变。执行记录和核对结果见 4.4 末尾，审核号里有什么见 4.5。
- **建议的预置内容**：就用仓库现成的演示种子（`server/src/demo/seed.ts`，和截图用的是同一份）：30 个商品（饮料、零食、日用品，没有烟酒，不用任何商品图，显示首字）；最近 7 天每天 2–3 笔卖出，含一笔抹零、一笔已撤销；一次整箱进货（可乐 2 箱）；一批 3 天后到期的牛奶、一批已过期的面包；一个收银员临时登记的「待确认」商品；可乐整箱码（1 箱 = 24 罐）；6 个「店里还没有」的演示条码留给审核员走登记新商品。条码全在 yuanhuishop.cn/review-barcodes 上。每天北京时间 16:00 自动恢复。
- **待办（要强哥点头，我来做）**：建演示店和审核号、开「看看演示」，一步一步的命令、会建哪些数据、怎么删、对正式店的影响都在下面 4.4；然后强哥用审核号登录看一遍（11/28 说好的）。

### 4.4 线上操作：建演示店 + 审核号 + 开「看看演示」（强哥 12/9 批准，当天 18:06–18:10 北京时间已按下面执行）

**先说结论**：一共两处线上写操作——在库里新建一家「演示小店」（带审核号），和把 `.env` 里的 `DEMO_LOGIN_ENABLED` 从 0 改成 1 并重建 api 容器。不碰黄总正式店的任何一行数据；唯一能看到的变化是黄总手机登录页会多一个「看看演示」按钮（他已经登录着，平时看不到登录页），以及重建 api 时有几秒连不上（App 离线能记，连上后自动补传）。全程约 10 分钟，建议放在晚上店里不忙的时候。

命令都在这台 Mac 上敲，先定义（和 runbook 里的 `C` 一样；双引号里的 `$C` 在本机展开后发到 ECS 执行，ssh 别名 `huang-shop`）：
```
C='docker compose -f /opt/yuanhui/compose.yml --project-directory /opt/yuanhui --env-file /opt/yuanhui/.env'
```
2026-12-09 只读查过：线上 `.env` 里已经有 `DEMO_LOGIN_ENABLED=0` 这一行；api 容器正常（healthy）。

**第 0 步：先拍一份备份**（runbook 的手动备份，什么都不改）
```
ssh huang-shop 'bash /opt/yuanhui/backup.sh'        # 看到 event=backup_ok 再往下
```

**第 1 步：只读确认现状**（不改任何东西）
```
ssh huang-shop "$C exec -T postgres psql -U yuanhui -d yuanhui -Atc \"SELECT name, is_demo FROM stores ORDER BY created_at; SELECT count(*) FROM accounts WHERE username='appreview'; SELECT count(*) FROM demo_stores;\""
```
预期：只有「联调测试店甲」「江阴市周庄元辉烟酒店」两家、都是 `f`；`appreview` 没人用（0）；`demo_stores` 0 行。不符就停下来问。

**第 2 步：在这台 Mac 生成审核号密码，只进钥匙串**（不显示、不进命令历史）
```
security add-generic-password -s yuanhui-review-account -a appreview -w "$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-14)"
```
密码 14 位字母数字。之后要填进 ASC「审核信息」的密码栏（审核员要看到明文，这是苹果的要求），强哥看演示店时也用它（`security find-generic-password -s yuanhui-review-account -w | pbcopy`）。

**第 3 步：建演示店和审核号**（第一处写操作）
```
security find-generic-password -s yuanhui-review-account -w \
  | ssh huang-shop "$C exec -T api node scripts/create-demo-store.ts --username appreview"
```
密码走标准输入，不进命令行。脚本是仓库现成的 `server/scripts/create-demo-store.ts`（镜像里在 `/app/server/scripts`，发布脚本也是这样在 api 容器里跑 `scripts/smoke-image.ts`），连库用容器自己的 `DATABASE_URL`。成功输出一行 `{"store_id": "...", "account_id": "..."}`，记进 runbook。

它会建（一个事务里，失败就什么都不留）：
- `stores` 一行：「演示小店」，`is_demo = true`；
- `accounts` 一行：用户名 `appreview`，`kind = review`（审核身份），存的是密码哈希；
- `demo_stores` 一行：记审核号密码哈希和下次重置时间（每天北京时间 16:00 把这家店恢复原样、密码恢复成这次设的）；
- 演示种子数据（`server/src/demo/seed.ts`，和条码页、截图同一份）：30 个商品和条码（含可乐整箱码、一个待确认的散装辣条）、最近 7 天的卖出（含抹零、一笔已撤销）、一次整箱进货、批次（3 天后到期的牛奶、已过期的面包）；种子是用一台「种子设备」走正常同步写进去的，写完这台设备就撤销了（`devices` 一行，已撤销）。
- 不建任何商品图；服务器的自动配图任务本来就跳过演示店（`image-fetch.ts` 里 `NOT s.is_demo`），不会因为演示店去查外部图库。

**第 4 步：打开「看看演示」**（第二处写操作，要重建 api 容器，几秒）
```
ssh huang-shop "sed -i 's/^DEMO_LOGIN_ENABLED=0\$/DEMO_LOGIN_ENABLED=1/' /opt/yuanhui/.env \
  && $C up -d --no-deps api && $C exec -T api printenv DEMO_LOGIN_ENABLED"            # 输出 1
curl -s https://api.yuanhuishop.cn/v1/config                              # 里面 "demo_login_enabled":true
```
开关只影响一个接口：`POST /v1/auth/demo`（关着时回 404）。它登进**最早建的那个审核号所在的演示店**，也就是第 3 步建的这家——「看看演示」和审核号进的是同一家店，所以审核员两种方式看到的一样。

**第 5 步：验证**（我做）
- 用审核号在模拟器上登录，按 Review Notes 走一遍（卖出 / 撤销 / 进货 / 换购 / 看账），再点一次「看看演示」确认能进；走完的数据下一个 16:00 自动恢复。
- 只读再查一次 `stores`：黄总正式店那一行、商品数、流水条数和第 1 步一样。

**第 6 步：强哥亲自看**（11/28 说好的）：强哥用 `appreview` + 钥匙串里的密码登录，看一遍演示店的商品和记录，觉得哪里不合适告诉我，改种子要走一个小 PR、重新建店。

**对黄总正式店的影响**
- 数据：没有。演示店是单独的一家店（单独的 store_id），所有查询按店隔离；每日重置只认 `is_demo = true` 且审核号 `kind = review` 的店，对别的店直接报错拒绝（`demo/reset.ts`）；注销清除任务也跳过演示店。
- 登录页：会出现「看看演示」。黄总家里人的手机都已登录，不会看到；万一谁退出了点进去，进的是写着「演示小店」的假数据店，不影响正式账。
- 重建 api：几秒不可用，App 离线照常记，恢复后自动同步。
- 报表、备份：备份会多备一家演示店（几百行），无所谓。

**怎么撤回 / 删除**
- 只关入口（随时可以，比如审核结束后）：把第 4 步的 `1` 改回 `0`，`$C up -d --no-deps api`，`printenv` 看到 `0`。审核号还能用密码登录（以后每次提交更新版本审核员都要用，**建议一直留着**）。
- 停用审核号：改审核号密码要重新跑重置逻辑，没有现成命令；最简单是关入口 + 不把密码给任何人。
- 整家删掉：**仓库里没有现成的删演示店脚本**（注销清除的 `deleteStoreRows` 只给正式店用，演示店被故意跳过）。真要删，我写一个只删 `is_demo = true` 那家店的小脚本，走 PR 评审后再跑；如果审核员拍过商品照片，OSS 上该店前缀下的图也要一起清。上架前后都不建议删。


**执行记录（2026-12-09，北京时间）**
| 步 | 时间 | 结果 |
|---|---|---|
| 0 备份 | 18:06 | `backup_ok`，备份 id `20261209T100606Z-e969ed5d852038bf` |
| 1 只读确认 | 18:06 | 两家店（联调测试店甲、江阴市周庄元辉烟酒店）都不是演示店；`appreview` 没被占；`demo_stores` 0 行；另外逐表记了两家店的行数（商品、条码、op、流水、批次、账号、设备） |
| — 核对镜像 | 18:07 | 线上 api 镜像（`591eee6`）里的 `seed.ts`、`reset.ts`、`catalog.ts`、`create-demo-store.ts` 和仓库 main 逐字节相同（sha256），种子就是截图和条码页那一份 |
| 2 密码 | 18:07 | 钥匙串新建 `yuanhui-review-account` / `appreview`，14 位，没显示过 |
| 3 建店 | 18:07 | `{"store_id":"403d5458-acb8-4bed-900f-f4aea8ae5907","account_id":"2f797e65-623c-429c-8e70-b42cbf30eaed"}`；演示小店：商品 31（30 + 待确认辣条）、条码 32、op 85、流水 69、批次 2、种子设备 1（已撤销）；下次重置 12/10 16:00 |
| 4 开入口 | 18:08 | 改前原样备份 `/opt/yuanhui/.env.bak-s60-20261209`（权限 600，和原文件一样）；`.env` 只差一行（第 14 行 0→1）；`up -d --no-deps api` 只重建了 api（postgres、caddy 和同机别的容器没动），几秒后 healthy；`printenv` = 1；`/v1/config` 的 `demo_login_enabled` = true |
| 5 核对 | 18:09 | 见下 |

**核对结果**（18:09，旧种子、旧条码页；新种子上线后按第 8 节第 4b 步重核）
- 审核号用钥匙串里的密码登录线上接口：200，进的是「演示小店」（`is_demo = true`）。「看看演示」接口：200，进的也是「演示小店」。核对用的两台设备随后登出（都已撤销，下次重置也会清）。
- 条码页（PDF）上已有商品的 31 个码：用审核号同步下来的演示店商品里逐个都有，商品名、售价（整箱码按整箱价 ¥66.00、24 罐）和条码页一致；辣条是「待确认」。6 个新商品码：店里没有，条码查询返回演示目录里的名称（演示可乐 330ml…演示牙膏 120g），不调付费接口。
- 网页 yuanhuishop.cn/review-barcodes 上的 15 个码：都在条码页里，也都在上面核对过；线上页面和仓库 main 的文件逐字节相同，用仓库的 `deploy/test/review-barcodes-scan.sh`（Chrome 截图 + 苹果 Vision 识别，原图和缩半两种）15/15 认出，没有多认。
- 两家正式 / 测试店前后逐表行数一致；api 日志 15 分钟内没有错误。
- 没做的：App 界面上点「看看演示」、用审核号登录——本机 Debug 包连的是本地服务器，连线上要 Release 包；放在第 8 节第 8 步真机冒烟一起做（强哥看审核号时也就顺带验了）。

**回滚（需要时）**
- 关入口：`ssh huang-shop "cp -p /opt/yuanhui/.env.bak-s60-20261209 /opt/yuanhui/.env && $C up -d --no-deps api && $C exec -T api printenv DEMO_LOGIN_ENABLED"`（输出 0）。备份文件是 12/9 改前的整份 `.env`；如果这之后 `.env` 又改过别的，就改用 `sed -i 's/^DEMO_LOGIN_ENABLED=1$/DEMO_LOGIN_ENABLED=0/'`。
- 演示店本身：见上面「怎么撤回 / 删除」（建议留着）。

### 4.5 审核号里有什么（给强哥看一屏）

**怎么进**：App 登录页输 `appreview` + 密码（这台 Mac 终端 `security find-generic-password -s yuanhui-review-account -w | pbcopy` 复制，粘到手机上），或者直接点「看看演示」——两种进的是同一家「演示小店」，全是假数据，和元辉正式店完全分开。

**店里有**
> ⚠️ 下面是**新种子**（PR #116）的内容。线上演示店 12/9 18:07 是用当时线上镜像里的旧种子建的（有「一次性打火机」和品牌名，每天 16:00 也还按旧种子恢复），**要等 PR #116 合并、发布一次服务器、演示店恢复一次之后，线上才是下面这样**（第 8 节第 4b 步）。强哥看审核号请等那之后。

- **31 个商品**（12/9 按强哥「烟酒、打火机删掉」「都改」换过种子：没有烟酒、打火机，全部用通用名，不出现任何品牌）：饮料 10（可乐、柠檬汽水、矿泉水、冰红茶、绿茶、橙汁饮料、功能饮料、纯牛奶、乳酸饮料、瓶装咖啡；可乐另有整箱码，1 箱 = 24 罐）、零食 10（红烧牛肉面、薯片、夹心饼干、切片面包、火腿肠、口香糖、奶糖、瓜子、巧克力、雪饼）、日用 10（抽纸、卷纸、牙膏、牙刷、香皂、洗发水、5号电池、垃圾袋、折叠雨伞、背心塑料袋）；外加 1 个收银员临时登记、等家里人确认的「散装辣条」。名称都带规格（如「可乐 330ml」「薯片 75g」），没有商品图（显示名称首字）。
- **最近 7 天的卖出**：每天 2–3 单，一天二三十块钱，其中一单抹了零、一单已撤销。
- **一次进货**：可乐 2 箱（¥96）。
- **快过期**：一批 3 天后到期的牛奶、一批已经过期的面包（「快过期的」里显示 2 样）。
- 每天北京时间 16:00 自动恢复成上面这样（日期跟着往后挪），审核员记的账第二天就没了。

**提示**：你看的时候随便点、随便记，都会在下一个 16:00 恢复。

---

## 5. Unlisted 申请（英文，填苹果的表单）

表单：https://developer.apple.com/contact/request/unlisted-app/ （强哥 Apple ID 登录）。表单具体有哪些栏苹果没公开，下面这段按「用户范围 + 为什么不适合公开」写，哪栏要哪段就贴哪段。

```
App: Yuanhui Zhangben (元辉账本). Apple ID: 6837138425. Bundle ID: cn.yuanhuishop.zhangben. Offered in China mainland only.

Who will use it: one small family-run neighbourhood convenience store in Jiangyin, Jiangsu, China — the owner, his family members and one cashier, about 3–6 phones in total. The developer builds and maintains the app for this shop.

Why it is not suitable for public distribution: it is the shop's own bookkeeping tool. Every account is created by the shop for its own family and staff; there is no public sign-up, so a member of the public who found it in search could not use it beyond the built-in demo. All data belongs to this one shop. We will share the direct link only with the shop's family and staff.

The app has been submitted to App Review with a note in Review Notes that we are requesting Unlisted distribution. It has no in-app purchases, no ads and no third-party SDKs.
```

时序（按苹果规则）：提交审核（Review Notes 已写 Unlisted）→ **当天**交这张表 → 审核通过后，版本停在「等待开发者发布」（因为改成了手动发布）→ Unlisted 批准后「定价与销售范围」里分发方式变成 Unlisted → 再点发布，拿链接给家里人。这样不会出现「过审后先公开上架」的空档。

---

## 6. 年龄分级、价格、销售范围

**年龄分级问卷**（按苹果现在的新问卷；11/19 新增的「共享位置」「约会与恋爱」两题 2027-01-12 前必答，一并答了）：

| 问题 | 答 |
|---|---|
| 家长控制（In-App Controls） | 否 |
| 年龄确认（Age Assurance） | 否 |
| 不受限制的网页访问 | 否（只用系统浏览器打开自己的隐私政策、帮助页） |
| 用户生成内容 | 否（记的账只在本店几台手机之间同步，不公开） |
| 社交媒体 / 13 岁以下禁用社交媒体 | 否 |
| 消息和聊天 | 否 |
| 共享位置 | 否 |
| 广告 | 否 |
| 粗俗/低俗幽默、恐怖/惊悚 | 无 |
| 酒精、烟草或药物的使用或提及 | 无（App 本身和演示店都没有；真实店记的是用户自己的私有数据） |
| 约会与恋爱 | 无 |
| 医疗或治疗信息、健康或保健话题 | 无 |
| 成人/暗示性主题、性内容或裸露、露骨的性内容 | 无 |
| 卡通/幻想暴力、写实暴力、长时间血腥/虐待暴力、枪支或其他武器 | 无 |
| 赌博、模拟赌博、竞赛、开箱（Loot Box） | 无 |
| 专为儿童设计（Made for Kids） | 否 |
| 年龄分级覆盖 | 不覆盖 |

预计结果：**4+**。

**价格**：免费（价格档 0），不设内购。
**销售范围**：只勾「中国大陆」，其余全部不选。中国大陆可用的前提是「App 合规」页的 ICP 备案号填对（苏ICP备2026094233号-2A，名称「元辉账本」与备案逐字一致）。

---

## 7. 截图

### 7.1 要哪些尺寸（苹果规格页，2026-12-09 查）
- 这个 App 只支持 iPhone（`TARGETED_DEVICE_FAMILY = 1`），不用 iPad 截图。
- 6.9 寸（大灵动岛）接受 1320×2868 / 1290×2796 / 1260×2736，**交这一套就行**，其余尺寸苹果自动缩。规格页总述里又写了「至少一张中号灵动岛（6.3 寸）截图」，前后矛盾，所以 6.3 寸（1206×2622）和 6.5 寸（1284×2778）也各截了一套（12/9 的成品在负责人那份材料的附件里，没进仓库；要重截用 `ios/scripts/store-shots.sh` 在 iPhone-17-Pro / iPhone-14-Plus 模拟器上跑），建议 **6.9 + 6.3 都传**，6.5 备用。
- 每个尺寸 1–10 张，PNG/JPEG，不能有透明通道。
- 2027 年 4 月起用 iOS 27.1 SDK 的 App 还要 iPhone Duo 截图，现在不用管。

### 7.2 截了哪几屏（`docs/screenshots/appstore/`，文件名就是顺序）

| # | 屏 | 放什么 |
|---|---|---|
| 1 | 首页 | 演示小店，「有 2 样快过期了」黄条、卖出/进货大按钮、换购、看账/商品/更多、刚记的一笔 |
| 2 | 卖出 | 扫进 3 样（薯片、红烧牛肉面、矿泉水×2），共 ¥16.00，取景框里是一张条码 |
| 3 | 看账 · 今天 | 今天卖了、赚了、记了几笔、卖得最好、快没货了 |
| 4 | 记的账 | 今天的每一笔，带「撤销」 |
| 5 | 快过期的 | 已过期的面包、快过期的牛奶，带「处理」 |
| 6 | 更多 | 大字模式、快过期、盘点、给家里人/收银员开通、已登录的手机、账号与密码（改密码、注销）、隐私政策、备案号 |

做法：本机临时数据库 + 本机服务端，用仓库里同一份演示种子建「演示小店」，Debug 包连本机，从登录页「看看演示」进去，逐页截整屏（脚本和测试在 PR 里：`ios/scripts/store-shots.sh`、`StoreShotsUITests`，以后界面改了能重截）。没用店里任何真实数据；模拟器状态栏统一 9:41、满电、系统语言简体中文。
- 截图上**不加营销文字**（Unlisted，不需要；也免得写出没有的功能）。
- 第 2 张的取景框：模拟器没有相机，原图是黑框加「这台机器没有相机」，我把黑框换成了一张对着条码的合成画面（条码就是审核页上矿泉水那个码）。合成由 `ios/scripts/store-shots-camfill.py` 做，原图是 `02-sell.png`。
- 第 6 张「更多」底部显示「版本 1.0」：12/9 用 `MARKETING_VERSION=1.0` 的构建、按新种子（通用名、无打火机）重截，和商店里的 1.0 一致。
- 已人工逐张看过：没有烟、酒、打火机、「烟酒店」字样，没有品牌名，没有包装图和 logo（12/9 按新种子重截）。

---

## 8. 提交前检查清单（按顺序）

「我」= Tomo；「强哥」= 强哥本人（聊天里回一句就行）；「强哥网页」= 要强哥登录 App Store Connect / 苹果网站。

| # | 步骤 | 谁 | 备注 |
|---|---|---|---|
| 1 | 看这份材料，定待定的几件事（联系人、清数据时点、品牌名、内容版权声明、谁来填 ASC、版权） | 强哥 | |
| 2 | 合并仓库 PR（上架材料留档、隐私清单、出口合规、截图脚本、隐私政策三处措辞） | 我 | CI + Opus/Codex 评审 |
| 3 | 发布隐私政策页（`deploy.sh` 带上 site，只换静态页） | 我（强哥点头） | 线上变更 |
| 4 | ✅ 12/9 已做：线上建演示店 + 审核号 `appreview`；`.env` 开 `DEMO_LOGIN_ENABLED=1`，重建 api（命令和影响见 **4.4**，先备份） | 我（强哥点头） | 两处线上写操作；不碰正式店数据；黄总登录页会多「看看演示」，无害 |
| 4b | **发布服务器，让演示店换成新种子**：PR #116 合并后按 runbook 发布（先备份；服务端代码只差演示种子，静态页带上首页、隐私政策、审核条码页），然后让演示店恢复一次（等 16:00，或把 `demo_stores.next_reset_at` 改到现在让 5 分钟一轮的重置任务接手；最近 1 小时有人用过就顺延 1 小时），再只读核对：线上演示店商品名里没有打火机、烟酒和品牌名，条码和条码页一致 | 我（强哥点头） | 不做这步，审核员看到的还是旧名字、条码页名称和 App 对不上 |
| 5 | **强哥用审核号登录，亲自看一遍演示店内容** | 强哥 | 11/28 说好的 |
| 6 | 店里测试数据清一次，黄总开始真实使用（数据带到上架） | 强哥定时点 → 我执行 | 时点待定 |
| 7 | 出 **Release 1.0** 新构建：main 上 Release 配置 archive；**提交前确认三处版本号一致**——`ios/project.yml` 的 `MARKETING_VERSION` 是 `1.0`（12/10 小 PR 从 `0.1.0` 改过来，`S30Tests.testMarketingVersionMatchesStoreVersion` 钉住；之后的 TestFlight 包也是 1.0）、上传后 ASC 构建显示 `1.0 (build 号)`、ASC 里的版本是「1.0」；build 号用 `ios/scripts/build-number.py`（北京时间 YYDDDHHmm，9 位，例如 12/10 03:05 是 `263440305`；带年份，跨年也变大，比以前的 8 位旧号都大，放得进服务端 `app_build` 的 integer）打包时传 `CURRENT_PROJECT_VERSION=$(ios/scripts/build-number.py)`，`server/test/build-number.test.ts` 钉住；跑 `release-check.sh`（Release：包里无 IP、无 ATS 例外、无私有 CA）；上传 | 我（版本号这个 PR 强哥点头） | 不是 TestFlight 那个 Beta 包；版本号对不上 ASC 不让选这个构建 |
| 8 | 新构建先进内部测试组，用审核号在真机上走一遍 Review Notes：卖出、撤销、进货、看账、注销入口，**加上用相机对着打印的 条码页 PDF（或屏幕上的）扫一两个已有商品码和 2000000000015 登记新商品**（模拟器没有相机，只有这一步没自动化） | 真机那部分需要强哥或黄总，我在旁边对 | 冒烟 |
| 9 | 用 API 填：文案、版权、类别、隐私政策网址、分级、免费、只中国大陆、审核信息（含审核号密码）、**审核附件 条码页 PDF**、发布方式改手动、选构建、传截图 | 我（需主会话明确放行 ASC 写操作）**或** 强哥网页 | 二选一 |
| 10 | App 隐私标签按第 3.2 节填并点「发布」 | **强哥网页** | 无 API |
| 11 | 「App 合规」页填 ICP 备案号 苏ICP备2026094233号-2A | **强哥网页** | 无 API |
| 12 | 在 ASC 里预览一遍（截图、文案、联系人电话） | 强哥网页 | |
| 13 | **点「提交审核」** | **强哥**（网页点，或明确让我用 API 提交） | |
| 14 | 当天交 Unlisted 申请表（第 5 节） | **强哥网页** | 无 API |
| 15 | 审核期间服务器不发布、不维护；演示店保持可用 | 我 | plan §10 |
| 16 | 过审 + Unlisted 批准后点「发布」，把链接发给家里人；家里每台手机从 App Store 装（同一 Bundle ID，登录状态保留），TestFlight 下线 | 强哥点发布，我发群 | |
| 并行 | 公安联网备案（yuanhuishop.cn，12/26 前，黄总那边/李小红本人刷脸）；号已下来（12/21，苏公网安备32028102004259号），挂在四个静态页底部 | 黄总那边 → 我 | 不挡苹果审核 |

---

## 附：被 Fable 改过的地方（详见 docs/appstore/fable-review.md）
- Review Notes 写明店的注册名（和隐私政策对上），说明是通用记账工具、不卖不推广商品，补开发者与店的关系。
- 去掉「这个入口不会被服务器关掉」的防御式说法；写明注销后仍能登录、可撤回；时区写 UTC；补相册/蓝牙不要权限。
- 隐私标签加报「电话号码」「其他财务信息」。
- 发布方式改手动，提交当天交 Unlisted 申请。
