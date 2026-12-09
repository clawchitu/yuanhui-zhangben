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
**营销网址**：留空（选填；根域名首页写着「经营烟酒」，不要挂到商店页上）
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

**登录信息**：需要登录 = 是；用户名 `appreview`（建议）；密码＿＿＿＿（建号时随机生成，存这台 Mac 钥匙串，建好后我填进来）
**联系人**：姓＿＿ 名＿＿ 电话＿＿＿＿ 邮箱＿＿＿＿（强哥填；苹果审核员会打这个电话）
**附件**：不放（授权书按 11/20 的决定，被要求了再补）

### 4.1 Review Notes（英文，填进 ASC；约 3,800 字节，上限 4,000；中括号那处填的话控制在 170 字节（约 25 个英文单词）内）

```
WHAT THIS APP IS
Yuanhui Zhangben (元辉账本) is an in-house bookkeeping tool for one small family-run neighbourhood retail shop in Jiangyin, Jiangsu, China (registered name: 江阴市周庄元辉烟酒店, the operator named in our privacy policy). The shop's family members use it on their own phones to record sales, stock-in, inventory counts and daily totals by scanning product barcodes. It is a generic bookkeeping tool: it does not sell, advertise or promote any product, takes no payments, and has no in-app purchases, ads or third-party SDKs. Accounts are created by the shop; there is no public sign-up.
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
- Stock in: Home > "进货" (Stock in) > "手输条码" > 2100000090013 (a case of 24 cans) > "就是它，加进去" > set "进了几箱" (number of cases) and "每箱进价" (cost per case) > "确认入库" (Confirm).
- New product (needs the camera): in Sell, scan 2000000000015 from the barcode page below. Our own server looks up the name (demo codes come from a built-in demo catalogue) and the new-product form opens with the name filled in. Typed codes only match products already in the store.
- Reports: Home > "看账" (Reports): today / this month, profit, best sellers, low stock, expiring items. "Today" follows Beijing time; if it is empty, record a sale first or tap "本月" (This month).
- Also: Home > "商品" (Products); "更多" (More) > "快过期的" (Expiring) / "盘点" (Stock count).
- Account deletion: "更多" (More) > "账号与密码" (Account & password) > "注销账号" (Delete account), confirm with the password. You stay able to sign in; the app shows the pending deletion with a button to withdraw it. Withdraw it to keep recording (the daily reset also withdraws it).

CAMERA AND PERMISSIONS
The camera is used only to scan product barcodes and sign-in QR codes, and to take an optional product photo. To try scanning, open https://yuanhuishop.cn/review-barcodes on a computer and point the phone at a barcode on the screen. Every step above except "New product" also works without the camera. "从相册选" (Choose from photos) uses the system photo picker; the app does not request photo library access. Bluetooth scanners work in keyboard (HID) mode; no Bluetooth permission is requested.
```

（中括号 [RELATIONSHIP…] 那处：强哥和店是什么关系就照实写一句，不想写就整句删掉。）

### 4.2 给审核员的说明（中文对照，给强哥看，不填进去）

- **这是什么**：江阴一家家庭小店（营业执照名「江阴市周庄元辉烟酒店」，就是隐私政策里的运营者）自用的记账工具，家里人在自己手机上扫条码记卖出、进货、盘点、每天的账。只是通用记账工具，不卖、不推广任何商品；不收款、无内购、无广告、无第三方 SDK。账号由店里开通，不开放注册。开发者（强哥个人账号）为这家店开发和维护 [关系]；店是数据控制方，App 备案在店名下。
- **分发**：用户只有这家店的老板、家人和收银员。本版本按 Unlisted 分发提交，同时提交 Unlisted 申请。只上中国大陆，只有简体中文。
- **怎么登录**（两种都进同一家只有假数据的「演示小店」）：①登录页点「看看演示」，不用账号；这个入口在正式版里对所有人都在，商店简介里也写了。②用上面的审核账号登录。第一次登录保持默认，点「好了，开始用」。演示店每天北京时间 16:00 自动恢复（正有人用就推后一小时）。
- **主要流程**（不需要第二台手机、不需要实物条码）：卖出（手输 2100000000036、2100000000111 → 收好钱了，记账；抹零）；撤销（首页「记错了」→ 整笔都撤销，或 看账 → 记了 N 笔 → 任一笔的「撤销」）；进货（手输 2100000090013 整箱码 → 就是它，加进去 → 进了几箱、每箱进价 → 确认入库）；新商品（要用相机：卖出页对着条码页扫 2000000000015，自己的服务器查到名称，进登记页；手输只能找店里已有的商品）；看账（今天按北京时间，空的话先卖一笔或点「本月」）；商品、快过期、盘点；注销（更多 → 账号与密码 → 注销账号，注销中仍能登录并撤回，每日恢复也会撤回）。
- **相机和权限**：只用来扫条码、扫登录码、可选的给商品拍照；想试扫码，电脑打开 yuanhuishop.cn/review-barcodes 用手机对着屏幕扫；除了「新商品」，以上每一步不用相机也能走通。「从相册选」用系统选图器，不要相册权限；蓝牙扫码枪是键盘模式，不要蓝牙权限。

### 4.3 演示账号：现状和建议的预置内容

- **现状（只读查过线上库）**：线上只有「联调测试店甲」和元辉正式店，**没有演示店，没有审核号**；`/v1/config` 里 `demo_login_enabled = false`，也就是现在线上登录页**没有**「看看演示」。
- **建议的预置内容**：就用仓库现成的演示种子（`server/src/demo/seed.ts`，和截图用的是同一份）：30 个商品（饮料、零食、日用品，没有烟酒，不用任何商品图，显示首字）；最近 7 天每天 2–3 笔卖出，含一笔抹零、一笔已撤销；一次整箱进货（可乐 2 箱）；一批 3 天后到期的牛奶、一批已过期的面包；一个收银员临时登记的「待确认」商品；可乐整箱码（1 箱 = 24 罐）；6 个「店里还没有」的演示条码留给审核员走登记新商品。条码全在 yuanhuishop.cn/review-barcodes 上。每天北京时间 16:00 自动恢复。
- **待办（要强哥点头，我来做）**：① 线上建演示店和审核号：`create-demo-store.ts --username appreview`，密码随机生成、只进钥匙串和 Review Notes；② ECS `.env` 改 `DEMO_LOGIN_ENABLED=1` 并重启 api；③ 强哥用审核号登录看一遍（11/28 说好的）。三步都是线上写操作。

---

## 5. Unlisted 申请（英文，填苹果的表单）

表单：https://developer.apple.com/contact/request/unlisted-app/ （强哥 Apple ID 登录）。表单具体有哪些栏苹果没公开，下面这段按「用户范围 + 为什么不适合公开」写，哪栏要哪段就贴哪段。

```
App: Yuanhui Zhangben (元辉账本). Apple ID: 6837138425. Bundle ID: cn.yuanhuishop.zhangben. Offered in China mainland only.

Who will use it: one small family-run neighbourhood retail shop in Jiangyin, Jiangsu, China (registered name: 江阴市周庄元辉烟酒店) — the owner, his family members and one cashier, about 3–6 phones in total. The developer builds and maintains the app for this shop.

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
- 已人工逐张看过：没有烟、酒、「烟酒店」字样，没有包装图和 logo。**但有品牌商品名**（可口可乐、农夫山泉、乐事……），品牌名是否改成通用名待负责人定。

---

## 8. 提交前检查清单（按顺序）

「我」= Tomo；「强哥」= 强哥本人（聊天里回一句就行）；「强哥网页」= 要强哥登录 App Store Connect / 苹果网站。

| # | 步骤 | 谁 | 备注 |
|---|---|---|---|
| 1 | 看这份材料，定待定的几件事（联系人、清数据时点、品牌名、内容版权声明、谁来填 ASC、版权） | 强哥 | |
| 2 | 合并仓库 PR（上架材料留档、隐私清单、出口合规、截图脚本、隐私政策三处措辞） | 我 | CI + Opus/Codex 评审 |
| 3 | 发布隐私政策页（`deploy.sh` 带上 site，只换静态页） | 我（强哥点头） | 线上变更 |
| 4 | 线上建演示店 + 审核号 `appreview`；`.env` 开 `DEMO_LOGIN_ENABLED=1`，重启 api | 我（强哥点头） | 线上写操作；开了以后黄总手机上的登录页也会出现「看看演示」，无害 |
| 5 | **强哥用审核号登录，亲自看一遍演示店内容** | 强哥 | 11/28 说好的 |
| 6 | 店里测试数据清一次，黄总开始真实使用（数据带到上架） | 强哥定时点 → 我执行 | 时点待定 |
| 7 | 出 **Release** 构建：main 上 Release 配置 archive，版本号 1.0（ASC 里的版本是 1.0，必须一致），build 号按北京时间；跑 `release-check.sh`（Release：包里无 IP、无 ATS 例外、无私有 CA）；上传 | 我 | 不是 TestFlight 那个 Beta 包 |
| 8 | 新构建先进内部测试组，用审核号在真机上走一遍 Review Notes：卖出、撤销、进货、看账、注销入口，**加上用相机对着 yuanhuishop.cn/review-barcodes 扫 2000000000015 登记新商品**（模拟器没有相机，只有这一步没自动化） | 真机那部分需要强哥或黄总，我在旁边对 | 冒烟 |
| 9 | 用 API 填：文案、版权、类别、隐私政策网址、分级、免费、只中国大陆、审核信息（含审核号密码）、发布方式改手动、选构建、传截图 | 我（需主会话明确放行 ASC 写操作）**或** 强哥网页 | 二选一 |
| 10 | App 隐私标签按第 3.2 节填并点「发布」 | **强哥网页** | 无 API |
| 11 | 「App 合规」页填 ICP 备案号 苏ICP备2026094233号-2A | **强哥网页** | 无 API |
| 12 | 在 ASC 里预览一遍（截图、文案、联系人电话） | 强哥网页 | |
| 13 | **点「提交审核」** | **强哥**（网页点，或明确让我用 API 提交） | |
| 14 | 当天交 Unlisted 申请表（第 5 节） | **强哥网页** | 无 API |
| 15 | 审核期间服务器不发布、不维护；演示店保持可用 | 我 | plan §10 |
| 16 | 过审 + Unlisted 批准后点「发布」，把链接发给家里人；家里每台手机从 App Store 装（同一 Bundle ID，登录状态保留），TestFlight 下线 | 强哥点发布，我发群 | |
| 并行 | 公安联网备案（yuanhuishop.cn，12/26 前，黄总那边/李小红本人刷脸）；拿到号后首页底部放出来 | 黄总那边 → 我 | 不挡苹果审核 |

---

## 附：被 Fable 改过的地方（详见 docs/appstore/fable-review.md）
- Review Notes 写明店的注册名（和隐私政策对上），说明是通用记账工具、不卖不推广商品，补开发者与店的关系。
- 去掉「这个入口不会被服务器关掉」的防御式说法；写明注销后仍能登录、可撤回；时区写 UTC；补相册/蓝牙不要权限。
- 隐私标签加报「电话号码」「其他财务信息」。
- 发布方式改手动，提交当天交 Unlisted 申请。
