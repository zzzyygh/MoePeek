# MoePeek

<p align="center">
  轻量原生的 macOS 菜单栏翻译工具，选中即译。
</p>

<p align="center">
  <a href="README.md">English</a> | 中文
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2015%2B-blue" alt="Platform" />
  <img src="https://img.shields.io/badge/swift-6.0-orange" alt="Swift" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-green" alt="License" /></a>
</p>

<p align="center">
  <img src="Resources/MoePeek-promo.webp" alt="MoePeek 预览" />
</p>

> **个人定制版。** 这是 [zzzyygh](https://github.com/zzzyygh) 基于 [cosZone/MoePeek](https://github.com/cosZone/MoePeek) 的定制版本。上游发布与 Issue 归原项目所有。

## 与上游的差异

**就地截图翻译**

- 每个识别出的文字行用它**自己那一行的背景色**擦除，译文按原文字号、字色、对齐方式重新排进去，
  看起来像同一页换了语言，而不是在图上贴一块板
- 先把行合并成段落再翻译，整段一次请求，而不是一行一个请求；列表项的项目符号会在译文前重绘
- 译文更长时先向右占用空白、再向下占用空行，之后才缩小；中日韩原地缩小；最小 70%，
  再放不下才截断加省略号
- 深色背景自动识别，出浅色字

**截图面板**

- 选区由程序自己绘制，因此知道截图在屏幕上的确切位置，结果精确覆盖原处
- **字符级选择**：用 Vision 提供的每字符框做命中，拖动选字、双击选词、⌘A / ⌘C、Esc
- **标注**：矩形、箭头、画笔、文字、马赛克；移动/编辑模式可拖动、改颜色字号、吸附到邻近文字行；
  撤销、重做、清除全部、选中后 Delete 删除
- 复制文字、复制图片、保存为以截图时间命名的 PNG
- 就地翻译的结果窗口使用同一个面板，译文的选中、标注、导出与截图一致

**快速截图**

- 独立快捷键（默认 ⌥X）：打开面板 / 直接识别文字到剪贴板 / 直接复制图片，在「设置 → 通用 → 截图」里选

## 功能

**翻译方式**

- **智能翻译**：优先使用选中内容，其次使用触发时保存的剪贴板快照；两者都为空时进入手动输入
- **划词翻译**：在任意应用中选中文字，浮窗即时展示翻译结果
- **OCR 截图翻译**：框选屏幕区域，识别并翻译其中的文字
- **剪贴板翻译**：一键翻译剪贴板中的内容
- **手动输入**：输入或粘贴文字进行翻译

**内置翻译服务**

| 免费 | API | LLM | 系统 |
|------|-----|-----|------|
| Google 翻译 | DeepL | OpenAI | Apple 翻译 |
| Bing 翻译 | 百度翻译 | Anthropic | *（macOS 15+，离线可用）* |
| 有道翻译 | 小牛翻译 | DeepSeek | |
| | 彩云小译 | OpenRouter | |
| | DeepLX | Requesty | |
| | | 智谱 GLM | |
| | | Ollama（本地） | |
| | | LM Studio（本地） | |

**更多特性**

- 智能语言检测，支持 14 种语言，自动切换翻译方向
- 翻译结果文本朗读，基于 Apple 内置语音合成
- 非激活浮窗，永远不会抢走当前应用焦点
- 三层文本抓取：Accessibility API → AppleScript → 剪贴板逐级回退
- LLM 结果 Markdown 渲染，并可选采集富文本，保留 Word 等应用中的格式和图片
- 所有快捷键均可自定义
- 基于 Sparkle 的自动更新

## 系统要求

- macOS 15 或更高版本
- 辅助功能权限（读取选中文本）
- 屏幕录制权限（OCR 截图）

## 安装

从 [GitHub Releases](https://github.com/cosZone/MoePeek/releases) 下载最新的 `.dmg` 或 `.zip`，将 `MoePeek.app` 拖入 `/Applications`。

如需使用本定制版的改动，请从源码构建（见[从源码构建](#从源码构建)）。

## 使用

首次启动时，MoePeek 会引导你完成权限设置：

- **辅助功能**：用于通过 Accessibility API 获取选中文本
- **屏幕录制**：用于 OCR 截图翻译

### 默认快捷键

| 操作 | 快捷键 |
|------|--------|
| 智能翻译 | 未设置 |
| 划词翻译 | `⌥ D` |
| OCR 截图 | `⌥ S` |
| 快速截图 | `⌥ X` |
| 手动输入 | `⌥ A` |
| 剪贴板翻译 | `⌥ V` |

所有快捷键均可在**设置 → 通用**中自定义。翻译服务与 API Key 在**设置 → 服务**中配置；快速截图的行为在**设置 → 截图**中选择。

### OpenClip 集成

使用 [OpenClip](https://github.com/ganeshmshetty/openclip) 时，可以将选中的文字直接交给 MoePeek 翻译：

1. 安装 MoePeek 并完成首次设置。
2. 从最新 Release 下载 [`MoePeek.openclipext.zip`](https://github.com/cosZone/MoePeek/releases/latest/download/MoePeek.openclipext.zip) 并解压。
3. 使用 OpenClip 打开 `MoePeek.openclipext`，确认安装扩展。
4. 选中文字，在 OpenClip 中选择 **MoePeek**。译文会显示在 MoePeek 浮窗中，沿用已配置的翻译服务和目标语言。

### PopClip 集成

如果你使用 [PopClip](https://www.popclip.app/)，可以直接从 PopClip 菜单栏一键触发 MoePeek 翻译。

**安装扩展：**

1. 确保 MoePeek 已安装并正在运行。
2. 从最新 Release 下载 [`MoePeek.popclipext.zip`](https://github.com/cosZone/MoePeek/releases/latest/download/MoePeek.popclipext.zip) 并解压。
3. 移除隔离属性，否则 macOS 可能阻止加载扩展：
   ```bash
   xattr -dr com.apple.quarantine /解压后的路径/MoePeek.popclipext
   ```
4. 双击 `MoePeek.popclipext`，PopClip 会自动完成安装。
5. 在任意应用中选中文字 → 点击 PopClip 栏中的 **MoePeek** 图标即可翻译。

> **提示：** 如果 PopClip 仍报错，请确认 MoePeek.app 本身也已移除隔离属性——参见下方[常见问题](#macos-提示已损坏无法打开)。

## 常见问题

### macOS 提示"已损坏，无法打开"

由于应用未经 Apple 公证，macOS Gatekeeper 可能会拦截。这并非文件损坏，而是系统安全机制。解决方法：

1. 打开**终端**（Terminal）
2. 执行：

```bash
sudo xattr -r -d com.apple.quarantine /Applications/MoePeek.app
```

之后即可正常打开。

### 引导页未显示 / 想重新触发引导流程

重置所有用户偏好设置，恢复到首次启动状态：

```bash
defaults delete com.nahida.MoePeek
```

重新打开应用即可。

## 从源码构建

需要 Xcode 和 [Tuist](https://tuist.dev) 4.148.3（版本固定在 `.mise.toml`；使用 mise 时运行 `mise install` 即可安装）。

```bash
cp Configurations/Signing.xcconfig.example Configurations/Signing.xcconfig   # 填入自己的签名信息
tuist install
tuist generate
xcodebuild -workspace MoePeek.xcworkspace -scheme MoePeek -configuration Debug build
```

运行单元测试（Swift Testing，target 为 `MoePeekTests`）：

```bash
xcodebuild test -workspace MoePeek.xcworkspace -scheme MoePeek -destination 'platform=macOS'
```

## 局限性与替代方案

MoePeek 是个人项目，不是商业级产品，在文本选择、窗口处理等方面可能仍存在边界情况。

如果你需要更健壮的解决方案，以下工具非常优秀：

- **[Clicknow](https://clicknow.ai/)** — 功能丰富、持续维护的划词翻译工具
- **[PopClip](https://www.popclip.app/)** — macOS 划词操作的标杆之作，拥有丰富的插件生态

## 参与贡献

欢迎提 Issue 和 PR。根据 AGPL-3.0 协议，衍生项目**必须同样开源**。

## 致谢

MoePeek 的诞生受到了 [Easydict](https://github.com/tisfeng/Easydict) 和 [Bob](https://github.com/ripperhe/Bob) 的启发。

依赖库：

- [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)：Sindre Sorhus
- [Defaults](https://github.com/sindresorhus/Defaults)：Sindre Sorhus
- [Sparkle](https://github.com/sparkle-project/Sparkle)：自动更新
- [Textual](https://github.com/gonzalezreal/textual)：Markdown 渲染

## 许可证

[AGPL-3.0](LICENSE) · 基于 [cosZone/MoePeek](https://github.com/cosZone/MoePeek)。
