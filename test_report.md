# AirImessage7 富文本与数学公式渲染验证报告

[PR #2 双轨 CI 检查页面](https://github.com/rarnhe/air-imessage-7/pull/2/checks)（最新提交的 GitHub Actions 运行链接由 `@lead` 推送分支 `feat/airimessage7-manifest-usb` 后同步跟踪；本报告严格区分本地自动化执行结果、CI 范围与 iOS 7 真机待检项目，**绝不将未执行的真机或未运行环境标记为 `PASS`**）。

---

## 1. 总体状态总览

| 检查类别 | 状态 | 说明 |
| --- | --- | --- |
| Track 1：C 核心单元测试（7 组，GCC / Clang / ASan+UBSan） | `PASS` | `test_message_core`、`test_richtext_core`（`md4c` + `air_markdown_core` + `air_math_layout_core`）、`test_math_layout_core`、`test_embed.sh` 全绿 |
| Track 1：仓库规范、清单同步、图标、零 Carbon/零位图静态扫描 | `PASS` | `node tests/test_repo_conventions.ts`、`npm run test:conventions` 全绿 |
| Track 1：TypeScript 类型检查（`tsc --noEmit`） | `BLOCKED`（本地无 `node_modules/typescript`，待 CI Ubuntu/Windows 实跑） | 仓库保持零 `node_modules` 与零 `npm install` 宿主机依赖；`.github/workflows/test.yml` 在 Ubuntu 与 Windows 双轨自动安装临时 `typescript` 并执行 |
| Track 2：iOS 7.0 `arm64` Theos 交叉编译与 IPA/DEB 包验 | `PASS` | `npm run build:ios7` 与 `npm run verify:packages` 零错误通过，`otool -hv`/`otool -L` 校验通过 |
| Track 1：Windows 11 + WSL2 实机组合 | `BLOCKED`（当前执行环境为 Linux Devbox） | `tests/run-tests.ts` 与 `scripts/build-ios7.ts` 已同步更新 Windows/WSL2 路径，并由 `.github/workflows/test.yml` 的 `windows-latest` 轨道验证宿主检查 |
| iOS 7.x `arm64` 真机运行时与视觉验收 | `DEVICE VERIFICATION REQUIRED` | 需在已越狱 iPad Air（iOS 7.x `arm64`）实机部署验证，见第 15 节完整清单 |

---

## 2. 清单与红线约束核验（`PASS`）

- **`app.manifest.json` 严格遵守**：`name=AirImessage7`、`bundleId=com.local.airimessage7`、`daemonName=airimessage7d`、`daemonLabel=com.airimessage7.daemon`、`tweakName=AirImessage7`、`runtimeDir=/var/mobile/Library/AirImessage7`、`minIosVersion=7.0`、`sdkVersion=11.4`、`archs=arm64`。`syncManifest(true)` 校验通过。
- **最低版本与工具链红线**：保持 iOS `7.0` deployment target 未提高；未要求 iOS 设备或 WSL 内安装 Node.js（`scripts/embed-config.sh` 仅用 `od` + `awk`，`test_embed.sh` 实测通过）；`.github/workflows/test.yml` 未新增 `macos-latest`；仓库内零 `.py` 文件与零 `python` 引用；`src/` 严格扁平（零 `mindepth 2` 目录）。
- **进程隔离**：`src/imessage/MessageHook.m` 仅在 `MobileSMS`（`com.apple.MobileSMS`）分支调用 `[AirRichTextRenderer initializeForMobileSMSIfNeeded]`；`SpringBoard` 与 `imagent` 绝不初始化富文本引擎、数学字体或 TextKit/LayoutManager Hook（`imagent` 仅在开关关闭时清理缓存）。

---

## 3. P0 第三方依赖溯源与移植核查（`PASS`）

| 依赖 | 上游仓库 | 固定 Tag / Commit SHA | 许可证 | 本地实核结果 |
| --- | --- | --- | --- | --- |
| `vendor/md4c/` | `https://github.com/mity/md4c` | `v0.6.0` / `7fc1815a5eeba2af7d6120a76202bf59f3b6e6e4` | MIT（`vendor/md4c/LICENSE`） | 仅纳入 `md4c.{h,c}`、`md4c-html.{h,c}`、`entity.{h,c}`、`LICENSE`、`SOURCE.md`；零修改、无 Demo/测试程序、离线编译通过 |
| `vendor/iosMath/` | `https://github.com/kostub/iosMath` | `2.5.0` / `838cddc01fdd67efd530f8bb67959ad2715f9b06` | MIT（`vendor/iosMath/LICENSE`） | 仅纳入 10 个核心 `.m` 源码及对应 `.h`，含 6 项最小移植补丁（见 `vendor/iosMath/SOURCE.md`）：去 `@import`、iOS 7 `[NSValue getValue:]`、纯 `CGContext*` 绘制、去 `@throw`/`@try` 兼容 `-fno-objc-exceptions`、进程内目录直载字体、去 `-Wsign-compare` 告警 |
| `Latin Modern Math` | 随 `iosMath 2.5.0` 分发 | 字体 `v1.959` / 度量表 schema `1.4` | GUST Font License / LPPL | `latinmodern-math.otf`（733,736 B）与 `latinmodern-math.plist`（309,222 B）仅打入 DEB `/var/mobile/Library/AirImessage7/fonts/`（`0644`），未混入 IPA |

---

## 4. 静态与二进制红线检查（零 Carbon / 零位图公式）（`PASS`）

- **源码静态检查**（`scripts/verify-packages.ts` 与 `tests/test_repo_conventions.ts`）：
  - `src/richtext/`、`src/imessage/MessageHook.m`、`vendor/iosMath/{lib,render}/` 全量扫描：零 `Carbon.framework` / `<Carbon/`、零 `UIGraphicsBeginImageContext*`、零 `UIGraphicsGetImageFromCurrentImageContext`、零 `CGBitmapContextCreate`、零 `UIWebView`、零 `WKWebView`、零 `MTMathUILabel`、零 iOS 11+ `[NSValue getValue:size:]`；
  - `src/richtext/` 与 `vendor/iosMath/` 除 `NSTextAttachmentContainer` 协议方法签名 `- (UIImage *)imageForBounds:` 外零 `UIImage` 使用，且 `AirMathAttachment.m` 内 `imageForBounds:` 实测强制 `return nil;`；
  - 全仓零 `object_setIvar`、零裸 `id *`、`src/imessage/richtext_core.{h,c}` 已彻底删除、零旧品牌名残留。
- **二进制 Mach-O 与 `otool -L` 检查**：
  - `AirImessage7.dylib`（751,152 B）：`MH_MAGIC_64` / `ARM64` / `DYLIB`，`minOS=7.0`，`dylibs=9`，链接 `CoreText.framework/CoreText`、`CoreGraphics`、`UIKit`、`Foundation`、`QuartzCore`、`CydiaSubstrate`、`libobjc`、`libSystem`，**`otool -L` 与 `LC_LOAD_DYLIB` 均零 `Carbon`、零 `WebKit`**；
  - `airimessage7d`（73,536 B）：`MH_MAGIC_64` / `ARM64` / `MH_EXECUTE`，`minOS=7.0`，`dylibs=8`（含 `Foundation`、`JavaScriptCore`、`ImageIO`、`CoreGraphics`、`MobileCoreServices`），**`otool -L` 零 `Carbon`、零 `WebKit`、零 `UIKit`**；
  - 二进制内包含 `AirRichTextRenderer`、`AirMathAttachment`、`AirMathDrawing`、`MTMathListBuilder`、`MTTypesetter`、`air_md_parse`、`air_math_layout_fit` 等符号及保留符号 `CKTypingIndicatorLayer`、`startPulseAnimation`、`SBApplicationIcon`、`Icon-On-76@2x.png`；不含 `SBBannerController`、`Carbon.framework`、`MTMathUILabel`、`WKWebView`、`UIWebView`、`CGBitmapContextCreate`、`getValue:size:`、`NSHTMLTextDocumentType`。

---

## 5. Track 2 iOS 7.0 `arm64` 构建与包验证（`PASS`）

执行命令：`npm run clean && npm run verify`（含 `tests/run-tests.ts` + `scripts/build-ios7.ts` + `scripts/verify-packages.ts`，以及 `sh -n postinst/prerm`）

- **`dist/AirImessage7.ipa`**（146,604 B）：
  - 仅包含 `Payload/AirImessage7.app/AirImessage7`（`arm64` `MH_EXECUTE`、`minOS=7.0`、无 `UIApplicationMain`）、`Info.plist`（`com.local.airimessage7`、`MinimumOSVersion=7.0`、`UIApplicationExitsOnSuspend=true`）及 10 张双态 PNG 图标；
  - **已确认零数学字体（`.otf`/`.ttf`）、零 `plist` 排版表、零 `vendor/` 文件泄露进 IPA `mainBundle`**。
- **`dist/com.local.airimessage7_1.0.0_iphoneos-arm.deb`**（839,016 B）：
  - 包含 `./Library/MobileSubstrate/DynamicLibraries/AirImessage7.dylib`（`0755`）、`AirImessage7.plist`（`0644`，`Executables: [MobileSMS, SpringBoard, imagent]`）、`./usr/local/bin/airimessage7d`（`0755`，`arm64` `MH_EXECUTE`、`minOS=7.0`）、`./Library/LaunchDaemons/com.airimessage7.daemon.plist`（`0644`）；
  - 包含独立字体目录 `./var/mobile/Library/AirImessage7/fonts/latinmodern-math.otf`（`0644`）与 `./var/mobile/Library/AirImessage7/fonts/latinmodern-math.plist`（`0644`）；
  - 确认 DEB 内无任何 `vendor/` 源码（`.c`/`.m`/`.h`/`.py`）或旧版 `banner.json` / `MessageBulletin.bundle`；
  - `DEBIAN/postinst` 经 `sh -n` 与 `verify-packages.ts` 校验通过：创建 `${RUNTIME_DIR}/fonts`，若不存在则初始化 3 字段 `/var/mobile/Library/AirImessage7/deepseek.json`（`{"llmUrl":"https://api.deepseek.com","llmApiKey":"","llmModel":"deepseek-flash"}`，`mobile:mobile`、`0600`）与 `#182` 逐字原版 `/var/mobile/Library/AirImessage7/test.md`（`# 一元二次方程与混合测试`，`mobile:mobile`、`0644`），随后重启 `imagent`、`MobileSMS`（确保 `AirMathRenderer` 若首次启动加载失败可随安装重启重新加载字体）与 `SpringBoard`。

---

## 6. 第一组自动化测试：Markdown（`PASS`）

执行测试：`tests/test_richtext_core.c -> test_group1_markdown`（真实调用 `air_richtext_detect_kind`、`air_md_parse`、`air_richtext_sanitize_html` 与 `vendor/md4c`）

- 覆盖：纯文本快速路径（`used_fast_path == true`）、`H1`~`H6`、**粗体**、*斜体*、***粗斜体***（嵌套 span 位累积校验）、~~删除线~~、行内代码、围栏代码块（含 `code_lang`）、无序/有序/任务列表（`[x]`）、引用块、GFM 表格（列对齐 `left`/`right` 与表头/表体）、安全链接（保留 `https://` URL，剥离 `javascript:`）、中文 + 英文 + Emoji（`🚀` UTF-8 原样保留）、HTML 检测与安全净化（剥离 `<script>`、`<iframe>`、`on*`、`javascript:`）。

---

## 7. 第二组自动化测试：LaTeX 数学语法（`PASS`）

执行测试：`tests/test_richtext_core.c -> test_group2_math_syntax`（联合 `air_math_check_complexity`）

- 覆盖：纯数学触发 `AIR_RICHTEXT_KIND_MATH_ONLY`；`$E=mc^2$`、`$\frac{a}{b}$`、二次求根 `$$x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}$$`、`\sqrt{a_1^2 + b_2^2}`、`\sum_{i=1}^{n} i^2`、`\int_{0}^{\infty} e^{-x} \, dx`、`\lim_{x \to 0} \frac{\sin x}{x}`、`\begin{pmatrix} a & b \\ c & d \end{pmatrix}`、`\(a_1 * b_2 + c_3\)`、`\[\frac{\partial f}{\partial x}\]`。
- 验证 LaTeX 反斜杠、公式内 `_` 和 `*` 未被 Markdown 误转为斜体/粗体，提取后的 LaTeX 全部通过复杂度上限检查。

---

## 8. 第三组自动化测试：混合排版（`PASS`）

执行测试：`tests/test_richtext_core.c -> test_group3_mixed_layout`（联合 `air_utf8_to_utf16_offset`）

- 覆盖：一元二次方程标题 + 勾股定理正文 + Emoji（`🚀`、`🎯`）+ 独立公式 + 列表行内公式混合文档；
- 校验 `🚀 $E=mc^2$ 🎯` 中 Emoji 代理对（UTF-16 长度 2）之后的公式起始偏移计算准确（`utf16_offset == 3`）。

---

## 9. 第四组自动化测试：异常与边界输入（`PASS`）

执行测试：`tests/test_richtext_core.c -> test_group4_edge_inputs` 与 `tests/test_math_layout_core.c -> test_complexity_and_quota_guards`

- 覆盖：
  - 货币金额（`$5`、`$10`、`$100`、`Save $50 when spending $200`）与转义 `\$` 不误判为数学公式；
  - JSON 配置对象（含 `banner` / `asrUrl` / `wakePrefixes`）命中纯文本快速路径；
  - 行内代码与围栏代码块内的 `$E=mc^2$`、`$$\frac{1}{2}$$`、`\(x+y\)` 保持代码样式（`math_count == 0`）；
  - 未闭合 `$` / `\(` / `\[` / `$$` 保留原文不拆解；空表达式 `$$   $$` / `\(  \)` / `$ $` 拒绝为非公式或 `AIR_MATH_FALLBACK_EMPTY`；
  - 非法 LaTeX / 括号不配对（`\frac{a}{b`、`a + b}` -> `AIR_MATH_FALLBACK_PARSE_ERROR`）、未知命令安全透传、超长公式（`> 2048` 字节 -> `TOO_LONG`）、深嵌套（24 层 `{` -> `TOO_DEEP`）、超大矩阵（`12x8` -> `MATRIX_TOO_LARGE`）、单消息超额公式数（`> 64` -> `TOO_MANY_FORMULAS`）；
  - 特殊 Unicode（组合重音符、RTL 阿拉伯文、ZWJ 复合 Emoji）；
  - Markdown 中 HTML 块可见正文保护（`<div>secret text</div>`、`<!-- c --> **m**`、`<div>\n**x** $a$\n</div>`、`<div>a < b</div>` 全文保留不丢字，`<script>` 内容剥离且前后块完整）。

---

## 10. 第五组自动化测试：排版度量、缓存与内存控制（部分 `PASS` / UIKit 部分 `DEVICE VERIFICATION REQUIRED`）

- **纯 C 度量、缩放与缓存策略核心**（`PASS`，`tests/test_math_layout_core.c`）：
  - `air_math_metrics_are_valid` 校验 `width > 0`、`ascent/descent >= 0`、`height == ascent + descent` 及 `NaN`/`Inf`/超限拒绝；
  - `air_math_layout_fit` 校验未超宽公式 `scale == 1.0`、超宽且 `>= 0.55` 缩放比时等比同步更新 `width`/`ascent`/`descent`/`height`/`baselineOffset`、低于 `0.55` 时返回 `AIR_MATH_FALLBACK_TOO_WIDE_UNREADABLE`；
  - `air_math_attachment_bounds` 返回 `(0, -descent, width, ascent + descent)`；
  - `air_math_map_spans_to_utf16` 验证 Emoji 前后多公式 `U+FFFC` 位置（`utf16Length == 1`）与回退原文时的 UTF-16 长度还原；
  - `air_richtext_build_cache_key` 验证按宽度（竖/横屏切换）、字号、RGBA 颜色、发送/接收方向、内容 128 位哈希与渲染版本严格隔离，且键中绝不包含敏感配置原文。
- **UIKit `NSCache` 与 `UIApplicationDidReceiveMemoryWarningNotification` 真机响应**：`DEVICE VERIFICATION REQUIRED`（Linux/Windows 无 UIKit 运行时，仅验证 iOS 7 `arm64` 交叉编译通过与源码静态实现）。

---

## 11. 第六组自动化测试：业务回归与本次 3 项新增改动 + `#183` 修复（纯 C / JS 逻辑 `PASS`，UIKit / 网络实机 `DEVICE VERIFICATION REQUIRED`）

- **`config@airbanner7` & `config@airvoice7` 隔离与普通账户隔离**（`PASS`）：`test_message_core.c`、`test_config.mjs`、`test_math_layout_core.c` 实测通过（含大小写与 `iMessage;-;mailto:` 前缀归一化、普通联系人与群聊隔离）。
- **新增 1 — 输入动画新起一行与平滑上下滚动数学核心**（`PASS`）：`tests/test_message_core.c -> test_typing_scroll_math` 验证 `typing_core.h` 的 `typing_scroll_expand` / `typing_scroll_restore`：长会话底部留白扩展与向下滚动、重复触发不叠加 `insetBottom`、消失后平滑恢复留白并向上回滚、用户上滑保留位置、短会话锚定顶部、负值/`NaN`/`Inf` 边界安全；`TypingIndicator.m` iOS 7 `arm64` 编译通过，真机交互标 `DEVICE VERIFICATION REQUIRED`。
- **新增 2 — `deepseek@airimessage7` 配置规范与会话隔离**（`PASS`）：
  - `tests/test_config.mjs` 全量验证 `src/daemon/config.js` 严格 3 字段校验合并（`llmUrl`/`llmApiKey`/`llmModel`）、拒绝未知字段（含旧字段名）、非法 URL、空 `llmModel`、NUL 字符、损坏 `{...}` JSON；`llmApiKey` 为空（含纯空白）时非 `{...}` 回传原文；已配置 `llmApiKey` 时非 `{...}` 返回 `{callDeepSeek: true, config, prompt}`（含无闭合 `}` 的普通文本）；
  - `tests/test_message_core.c` 验证 `deepseek@airimessage7` 单聊识别、群聊 `+` 拒绝、65s IPC 超时（`imb_account_ipc_timeout_sec`）及 `.deepseek_init_sent` 标记读写（`imb_has_deepseek_init_sent` / `imb_mark_deepseek_init_sent`）；
  - `tests/test_richtext_core.c` 验证 3 字段 `deepseek.json` 命中纯文本快路径且 `air_should_bypass_richtext_for_conversation` 对 `deepseek@airimessage7` 纯 `{...}` JSON 旁路、对非 JSON Markdown 回复正常渲染；
  - `src/daemon/main.m`（`NSURLSession` `ephemeralSessionConfiguration` 60s、自动拼接 `/chat/completions`、日志/回复密钥脱敏）与 `MessageHook.m`（首次建会话/激活拉取 `action:"init"`）交叉编译通过，真机联网调用与首条消息注入标 `DEVICE VERIFICATION REQUIRED`。
- **新增 3 & `#183` 修复 — `test@airimessage7` 与原版 `test.md` 精确解析**（`PASS`）：
  - `tests/test_message_core.c` 验证 `test@airimessage7` 单聊识别、3s 超时与拦截策略；
  - `tests/test_richtext_core.c -> test_user_testmd_sample_and_pure_json` 验证 `#182` 逐字原版 `# 一元二次方程与混合测试` `test.md` 经 `#183` 修复后精确提取 **7 个行内公式 + 2 个独立公式**（含二次求根公式与 `2x2` 矩阵，首尾空白正确修剪）、全部通过 `air_math_check_complexity`，且 `> 价格防误判：... $5 ... $10 ... $100。`（UTF-8 中文句号边界）、`` `$x^2$` `` 行内反引号代码及 ` ```tex $E=mc^2$ ``` ` 代码块均零误判（不再跨换行配对）；`air_should_bypass_richtext_for_conversation("test@airimessage7", ...)` 恒为 `false`。
- **新增 4 & Bug 1 修复（`IMG_1497.PNG` 实机公式占位框空白）— `AirMathDrawing` 矢量直绘放行与 `notShown` 非跳过（逻辑/静态 `PASS`，`IMG_1498.PNG` 已确认纯矢量数学公式像素清晰渲染）**：
  - `tests/test_math_layout_core.c -> test_vector_drawing_gates_and_top_inset_clamp` 实测验证 `air_math_drawing_should_allow_layout_manager`、`air_math_drawing_should_render_glyph`、`air_math_resolve_glyph_baseline_y`。
- **新增 5 & `IMG_1498.PNG` 三项真机问题修复（纯 C / 静态守卫 `PASS`，实机复核 `DEVICE VERIFICATION REQUIRED`）**：
  - **问题 1（P0 公式纵向错位 / 向下重叠下一行）**：`tests/test_math_layout_core.c` 验证 `air_math_compute_clamped_baseline_y`——独立公式（`is_display_mode == true`）按 `used_line_height` 居中，行内公式（`is_display_mode == false`）钳制在 `[line_top + ascent, line_top + used_line_height - descent]`（常规小 `descent` 公式保持原基线，`\\sum`/大 `descent` 公式不再下压重叠下一行）；`AirMathDrawing.m` 接入 `lineFragmentUsedRectForGlyphAtIndex:`，`AirMarkdownParser.m` 独立公式段前/段后间距设为 `6.0`。
  - **问题 2（P1 首行 H1 顶部裁剪）**：`tests/test_repo_conventions.ts` 校验 `AirTextKitHooks.m` 对已渲染气泡设置 `clipsToBounds = NO`（含 `TextContainer` 子视图）与 `contentOffset = CGPointZero`（`prepareForReuse` 恢复 `YES`），`AirMarkdownParser.m` 为 Heading 增加 `minimumLineHeight = ceil(hFont.lineHeight + 4.0)` 与 `paragraphSpacing = 5.0`。
  - **问题 3（P0 切换联系人崩溃闪退）**：`tests/test_repo_conventions.ts` 校验 `AirTextKitHooks.m` 已彻底移除 `messageForBalloonView:`（仅走关联对象与只读 `conversation -> chat -> chatIdentifier` 严格 `isKindOfClass:`）、`AirMathDrawing.m` 入口强制 `[NSThread isMainThread]` 与 `rangeOfString:@"\\uFFFC"` 快速过滤、`MTMathListDisplay.m` `dealloc` 强制 `if (_line) { CFRelease(_line); _line = NULL; }`、`TypingIndicator.m` 切会话/来信传 `ReleaseMessage(NO)` 禁止重入刷新且滚动/定位校验 `controller.view.window != nil`（全仓编译保持 `-fno-objc-exceptions` 无 `@try/@catch`）。
- **新增 6 & `#211` 五项体验与性能架构升级（纯 C / 静态守卫 `PASS`，真机视觉与切会话实测 `DEVICE VERIFICATION REQUIRED`）**：
  - **需求 1（围栏代码块深色圆角卡片 `#1C1E2B` + 语言角标）**：`tests/test_richtext_core.c -> test_ast_serialization_and_native_html_to_md` 验证 `air_md_parse` 精确提取 `code_lang`（如 ` ```tex ` -> `"tex"`、无语言为 `NULL`）且块内 `$E=mc^2$` 不触发公式解析；`tests/test_repo_conventions.ts` 校验 `AirMarkdownParser.m` 附带 `kAirRichTextCodeBlockAttributeName` 并移除逐字背景色，`AirMathDrawing.m` 在 `origImp` 前调用 `AirDrawCodeBlockCardsInGlyphRange` 使用 `CGContextAddArcToPoint` + CoreText `CTLineDraw` 纯矢量绘制圆角卡片与大写语言角标（零 `UIImage`、零 Carbon）。
  - **需求 2（首行 Heading 顶距收敛）**：`tests/test_math_layout_core.c` 验证 `air_richtext_adjust_top_alignment_inset` 在首行含 `AirMathAttachment` 时保持 `0.0`，仅首行 Heading 时收敛为 `min(orig_top_inset, 4.0)`（`4.5 -> 4.0`、`8.0 -> 4.0`、`3.0 -> 3.0`）；`AirMarkdownParser.m` Heading `minimumLineHeight` 设为 `ceil(hFont.lineHeight + 1.0)`。
  - **需求 3（输入动画缩小防闪回）**：`tests/test_repo_conventions.ts` 校验 `TypingIndicator.m` 使用 `CATransaction` + `setCompletionBlock:` 包裹 `startShrinkAnimation` 并通过 `setDisableActions:YES` 立刻置 `indicator.opacity = 0.0f`（零完成瞬间弹出闪回）。
  - **需求 4（零切会话闪退 + 宽度分桶 + 去 WebKit/去同步日志 + L1/L2 固化缓存）**：
    - `tests/test_math_layout_core.c` 验证 `air_richtext_quantize_width` 按 `32.0pt` 分桶（最小 `120.0pt`，如 `532pt`/`540pt` 同落 `512pt`）；
    - `tests/test_richtext_core.c -> test_ast_serialization_and_native_html_to_md` 实测验证纯原生 `air_richtext_html_to_markdown_alloc`（零 WebKit `NSHTMLTextDocumentType`，正确转换标题/粗斜体/代码/列表/安全链接并剥离 `<script>`/`javascript:`），以及版本化 AST 二进制 `air_md_doc_serialize` / `air_md_doc_deserialize` 往返无损（含表格/链接/公式/`code_lang`）与魔数/版本号（`AIR_RICHTEXT_RENDER_VERSION=3u`）/截断/尾字节异常安全拒绝；
    - `tests/test_repo_conventions.ts` 与 `scripts/verify-packages.ts` 静态禁止全仓代码中出现 `NSHTMLTextDocumentType`，并校验 `gAirRichTextDiagEnabled = NO`、`gLastKnownScreenBucketWidth`、`gInSizeThatFits` 重入锁（禁止 `sizeThatFits:` 内调 `setContainsHyperlink:`）及 `AirRichTextCache.m` L1 LRU 热表（`_hotRenderedDict`/`_hotMathDict`）+ L2 `/var/mobile/Library/AirImessage7/cache/*.ast`（受保护配置与纯 JSON 严格旁路）。
  - **需求 5（统一正文行距与带属性 `\n`）**：`tests/test_repo_conventions.ts` 校验 `AirMarkdownParser.m` 将 `bodyMinLineHeight = ceil(baseFont.lineHeight + 2.0)` 与 `bodyLineSpacing = 3.0` 统一应用至 `PARAGRAPH`/`LIST_ITEM`/`QUOTE`/`TABLE`，且全文件零无属性 `[[NSAttributedString alloc] initWithString:@"\n"]`。
- **新增 7 & `#218` 三项真机视觉与稳定性再升级（纯 C / 静态守卫 `PASS`，实机复核 `DEVICE VERIFICATION REQUIRED`）**：
  - **改动 1（浅灰圆角代码块框 + 对称间距不侵占上一行）**：`tests/test_repo_conventions.ts` 校验 `AirMarkdownParser.m` 携带 `isLightText` 元数据并恢复 `baseColor`、`AirMathDrawing.m` 使用对称 `topPad = 4.0` / `bottomPad = 4.0`（彻底禁止 `minY - 14.0` 向上侵占上一行）与浅灰填充（`0.065` 灰气泡 / `0.18` 蓝气泡），`AIR_RICHTEXT_RENDER_VERSION` 升至 `3u` 自动淘汰旧版深色块缓存。
  - **改动 2（行内公式上下标视觉重心锁定同行文字基线）**：`tests/test_math_layout_core.c` 实测 `air_math_compute_inline_aligned_baseline_y`——当同行存在有效普通文字基线 `peer_text_baseline_y > 0.01` 时优先锁死 `line_top + peer_text_baseline_y`（消除含上下标公式与普通公式 1–4pt 高度差），仅超高公式（如 `\sum`）钳制于 `[line_top + ascent, line_top + used_h - descent]`；`AirMathDrawing.m` 遍历 `lineGlyphRange` 提取首个普通文字 glyph 基线传入该函数。
  - **改动 3（根治切换联系人闪退）**：`tests/test_repo_conventions.ts` 校验 `src/Makefile` 与 `src/imessage/Makefile` 已切换 `-fobjc-exceptions`、`AirTextKitHooks.m` 与 `AirMathDrawing.m` 全部 Hook/绘制入口均由 `@try / @catch` + `[RichText:EXC]`（`AirRichTextLogException`）兜底、两个 `sizeThatFits` Hook 已彻底移除 `AirConfigureTextViewForRichText` 调用、且全局禁止修改 `UIScrollView` `contentOffset`。
- **新增 8 & `#225` 三项精准修复（纯 C / JS / 静态守卫 `PASS`，实机渲染与图片多模态联网 `DEVICE VERIFICATION REQUIRED`）**：
  - **需求 1 & 2（彻底消除代码块灰框上下边缘重叠）**：`tests/test_math_layout_core.c` 实测 `air_code_card_compute_vertical_bounds`——跳过首行 `paragraphSpacingBefore = 12.0` 精确从 `first_glyph_top`（`first_line_top + first_base - ascender`）起算 `top_pad = 6.0`（且 `>= first_line_top + 4.0`），并从含负下伸部 `font_descender` 的 `last_glyph_bottom`（`last_line_top + last_base - descender`）起算 `bottom_pad = 7.0`；`AirMarkdownParser.m` 将代码块 `paragraphSpacingBefore`/`paragraphSpacing` 设为 `12.0`，`AirRichTextTypes.h` 升级 `AIR_RICHTEXT_RENDER_VERSION` 为 `4u` 自动淘汰旧缓存。
  - **需求 3（`deepseek@airimessage7` 图片压缩多模态提问）**：
    - `tests/test_message_core.c` 验证 `imb_should_intercept_outgoing_with_attachments`（带附件时即使 `text` 为空或仅 `\uFFFC` 仍允许拦截 `deepseek@airimessage7`，保留普通账号隔离与 `bridge_enabled == false` 放行）；
    - `tests/test_config.mjs` 验证 `configCommand(..., hasImages)` 4 参数规则：`hasImages === true` 时不把空文本或 `{...}` 当配置 JSON 报错（无 key 回传配置，有 key 直接返回 `{callDeepSeek: true}`）；
    - `tests/test_repo_conventions.ts` 校验 `src/daemon/Makefile` 仅链接 `Foundation JavaScriptCore ImageIO CoreGraphics MobileCoreServices`（零 Carbon、零 UIKit），`src/daemon/main.m` 使用 `CGImageSourceCreateWithURL` / `CGImageDestinationCreateWithData` 自适应 JPEG 压缩并编码 `data:image/jpeg;base64,`，`src/imessage/MessageHook.m` 接入 `ExtractMessageImagePaths` 与 IPC `imagePaths`。
- **新增 9 & `#235` 两项真机根因修复（纯 C / 静态守卫 `PASS`，实机渲染与相册图片多模态 `DEVICE VERIFICATION REQUIRED`）**：
  - **问题 1（代码块显式 10pt 空白间隔行 + 对称 5pt 灰框 + `AIR_RICHTEXT_RENDER_VERSION 5u`）**：`tests/test_math_layout_core.c` 校验 `AIR_RICHTEXT_RENDER_VERSION == 5u` 与 `air_code_card_compute_vertical_bounds` 对称 `5.0pt` 内边距；`tests/test_repo_conventions.ts` 校验 `AirMarkdownParser.m` 将代码块自身 `paragraphSpacingBefore = 0.0` / `paragraphSpacing = 0.0` 归零，块前与块后（含 `\u200B` 文末兜底）显式插入独立 `10pt` 空白间隔行（`minimumLineHeight = 10.0`、`maximumLineHeight = 10.0`，不带代码块卡片属性）。
  - **问题 2（`~/` 路径展开 + 魔数检测 + 禁发 `\uFFFC` 占位符给 DeepSeek）**：`tests/test_repo_conventions.ts` 校验 `MessageHook.m` 接入 `ExpandMobilePath`（展开 `~/` -> `/var/mobile/` 与 `file://`）、`FileHasImageMagicBytes`、`Transfer extract:` 诊断及附件未读到时直接返回中文错误提示（绝不把裸 `\uFFFC` 发给 DeepSeek），且 `src/daemon/main.m` 同步在 `ResolveSafeAttachmentPath` 展开 `~/` 并由 `HandleCommand` 过滤 `\uFFFC`（空内容直接拦截返回 `"未收到有效文字或图片内容。"`）。
- **原文保留与复制无 `U+FFFC`**：`AirMathAttachment.m` 与 `AirTextKitHooks.m` 编译及符号检查通过；真机复制粘贴行为标 `DEVICE VERIFICATION REQUIRED`。
- **模拟正在输入与图标开关**：`test_typing_callback_sequence` 与 `test_typing`（1500 种时长、5 入口合并、旧定时器作废、来信/切换撤回）在 `test_message_core.c` 全过；`IconHook.m` 与 `TypingIndicator.m` 符号在 `AirImessage7.dylib` 中验证存在。
- **原生图片附件不被替换**：`AirRichTextRenderer.m` 在渲染前检查 `NSAttachmentAttributeName` 原生非数学附件短路透传（静态与编译通过，真机图文消息实测标 `DEVICE VERIFICATION REQUIRED`）。

---

## 12. 第七组自动化测试：压力测试与实测耗时（`PASS`）

以下均为本机真实执行 `tests/test_richtext_core` 与 `tests/test_math_layout_core` 输出的实测耗时（`CLOCK_MONOTONIC`）：

| 压测项 | GCC (`-O2`) | Clang (`-O2`) | GCC ASan+UBSan (`-O1 -g`) | 状态 |
| --- | --- | --- | --- | --- |
| 1000 条普通消息（快路径） | `0.59 ms` | `0.53 ms` | `6.09 ms` | `PASS` |
| 500 条 Markdown 消息 | `1.69 ms` | `1.38 ms` | `20.20 ms` | `PASS` |
| 200 条含公式消息（解析+复杂度检查） | `0.61 ms` | `0.61 ms` | `5.56 ms` | `PASS` |
| 1000 次同公式重复解析 + 缓存键计算 | `1.97 ms` | `1.82 ms` | `19.13 ms` | `PASS` |
| 500 个不同公式解析 | `0.72 ms` | `0.63 ms` | `8.82 ms` | `PASS` |
| 20000 次缓存键失效重建 + 复杂度 + 等比缩放 | `18.70 ms` | `18.35 ms` | `56.65 ms` | `PASS` |

---

## 13. 多编译器与内存安全验证（`PASS`）

- `make -C tests test CC=gcc`（`-std=c99 -Wall -Wextra -Werror -O2`）：`PASS`
- `make -C tests test CC=clang`（`-std=c99 -Wall -Wextra -Werror -O2`）：`PASS`
- `gcc -std=c11 -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined` 全量运行 `test_message_core`、`test_richtext_core`、`test_math_layout_core`：零 ASan 越界/泄漏、零 UBSan 未定义行为，`PASS`
- `npm run clean && npm run verify`（`tests/run-tests.ts` + `scripts/build-ios7.ts` + `scripts/verify-packages.ts`）：`PASS`

---

## 14. 既有功能与构建回归摘要（`PASS`）

- **配置会话（`tests/test_config.mjs`）**：ES5 规则在 Node 22 实测通过 `config@airbanner7`、`config@airvoice7` 查询/合并写入/密钥保留/非法拒绝，以及 `deepseek@airimessage7` 3 字段（`llmUrl`/`llmApiKey`/`llmModel`）合并校验、空 key 回传原文、有 key 触发 `callDeepSeek` 与 `hasImages` 多模态绕过配置解析。
- **无 Node 嵌入与清单同步（`tests/test_embed.sh` & `scripts/manifest.ts`）**：仅用 `od` + `awk` 生成 C 数组并逐字节与含中文及 CRLF 样本比对一致；清单同步在只读模式下通过。
- **输入状态核心（`tests/test_message_core.c`）**：覆盖同 GUID 回显、本人消息、空回执、未知方向、同会话重建、不同会话隔离、`.deepseek_init_sent` 读写、带图附件拦截、65s/3s 超时与输入动画滚动数学。

---

## 15. 真机待验证清单（`DEVICE VERIFICATION REQUIRED`）

> 以下项目无法在 Linux/Windows 宿主机或交叉编译中替代执行，必须在已越狱 iOS 7.x `arm64` 设备（iPad Air）安装 `AirImessage7.ipa` 与 `com.local.airimessage7_1.0.0_iphoneos-arm.deb` 后逐项核查屏幕上实际渲染与交互表现：

1. **围栏代码块显式 10pt 空白行与对称 5pt 灰框（`#235` 问题 1）**：向 `test@airimessage7` 发送 `test.md`，实机核对 ` ```tex\n$E=mc^2$\n``` ` 上方与 `` `$x^2$` `` 底边之间存在干净留白（`10pt` 空白行 - `5pt` 灰框上边距 = `5pt` 净空隙，零贴边重叠）；文末最后一块代码块下方因 `\u200B` 占位行也保留清晰底边距，`$E=mc^2$` 文字在灰框内垂直居中不被气泡底边裁切。
2. **`deepseek@airimessage7` 发送相册图片 `~/` 展开与禁发占位符（`#235` 问题 2）**：
   - 向 `deepseek@airimessage7` 发送纯图片以及图文混合消息，核查 `/var/mobile/Library/AirImessage7/airimessage7d.log` 输出 `[imagent] Transfer extract: guids=1 paths=1`（`~/` 正确展开为 `/var/mobile/`，Magic Bytes 识别正常）；
   - 确认不再出现把 `\uFFFC` 占位符当文本发送给 DeepSeek 的情况；确认 ImageIO 压缩（`<= 1280px`、`<= 350KB` JPEG）后多模态问答正常回复。
3. **行内公式上下标与普通公式水平基线对齐（`#218` 改动 2）**：核对同句内 `$a^2+b^2=c^2$`、`$x=2$`、`$y=x^2=4$`、`$ax^2+bx+c=0$` 与普通汉字处于同一视觉基线、无 1–4pt 上下跳变；`\sum` 与独立公式垂直居中不压下一行。
4. **首行 Heading 顶距与统一正文行距（`#211` 需求 2 & 5）**：核对首行 `# 一元二次方程与混合测试` 顶部笔画完整且与气泡顶边留白紧凑适中；向 `deepseek@airimessage7` 发送长篇问答，核对正文、加粗、行内代码、列表与引用段间行距均匀一致。
5. **输入动画缩小防闪回（`#211` 需求 3）**：触发对方“正在输入”气泡后等待超时缩小或收到回复，核对缩小动画完成移除瞬间**无短暂重新弹出闪烁**，且动画新起一行上下平滑滚动无残留底部空白。
6. **极速切换联系人零闪退、异常兜底与 L1/L2 固化缓存（`#211` 需求 4 & `#218` 改动 3）**：
   - 在 iPad 左侧联系人列表快速连续切换 `test@airimessage7`、`deepseek@airimessage7`、`config@airbanner7` 与普通联系人 30+ 次（含正在输入动画激活期间切换），确认 `MobileSMS` 零闪退、无 `[RichText:EXC]` 异常或卡顿且切回已看会话秒开；
   - 杀掉并重启 `MobileSMS` 后再次打开上述长 Markdown 会话，确认 `/var/mobile/Library/AirImessage7/cache/` 下为 `md_v5_*` 缓存（旧 `v4` 自动淘汰），且无 `config@*` 或 `deepseek.json` 敏感配置落盘；
   - 测试含轻量 HTML 标签（如 `<b>bold</b><br><i>italic</i>`）消息确认纯原生转 Markdown 正常渲染，零 WebKit 卡顿或重入。
7. **`deepseek@airimessage7` 初始配置下发、修改与联网问答渲染**：确认 `/var/mobile/Library/AirImessage7/deepseek.json` 为 3 字段（`0600`），首次建会话收到原始 JSON，发送 `{"llmApiKey":"sk-..."}` 回复 `"收到！"`（日志与回复零密钥泄露），联网问答正常走矢量渲染。
8. **`CKBalloonTextView` 与 `CKTextBalloonView` 宽度 ±1pt 一致性 & 无图附件占位检查**：核对气泡宽高与换行无抖动/截断，且无系统“missing image”占位图标框。
9. **字体路径加载、蓝/灰气泡对比度、横竖屏/1GB 内存压力、长按复制与开关**：确认从 `/var/mobile/Library/AirImessage7/fonts/latinmodern-math.otf` 加载字体；快速旋转横竖屏重排；长按复制含公式气泡还原原始 Markdown/LaTeX（无 `U+FFFC`）；原生图片附件在普通联系人会话不被替换；连续点击桌面图标双态切换正常。

---

## 16. 已知限制与风险追踪

- 仅支持 `iosMath 2.5.0` 内置常用 TeX/LaTeX 数学命令，不支持自定义宏（`\newcommand`）、TikZ、复杂化学式或外部宏包；超限或不支持命令安全回退原始 LaTeX。
- 超宽公式在缩放比低于 `0.55` 时自动回退原始 LaTeX，保证可读性而非无限压扁。
- 轻量 HTML 已由纯原生 `air_richtext_html_to_markdown_alloc` 转为 Markdown 交由 `md4c` 渲染，彻底移除 `NSHTMLTextDocumentType`（零 WebKit）；复杂 CSS/脚本标签按安全规范剥离。
- 本地环境下 `tsc --noEmit` 与 Windows 11 + WSL2 实机组合标记为 `BLOCKED`（由 GitHub Actions Ubuntu + Windows 双轨 CI 覆盖验证）。
