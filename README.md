# MoePeek

<p align="center">
  A lightweight, native macOS menu bar translator. Select text, get translation.
</p>

<p align="center">
  English | <a href="README_zh.md">中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2015%2B-blue" alt="Platform" />
  <img src="https://img.shields.io/badge/swift-6.0-orange" alt="Swift" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-green" alt="License" /></a>
</p>

<p align="center">
  <img src="Resources/MoePeek-promo.webp" alt="MoePeek Preview" />
</p>

> **Personal fork.** This is [zzzyygh](https://github.com/zzzyygh)'s customized build of
> [cosZone/MoePeek](https://github.com/cosZone/MoePeek). Upstream releases and issues belong to the
> original project.

## What's different

**In-place OCR translation**

- Each recognized line is covered with **its own measured background**, then the translation is laid
  out at the original ink's size, colour and alignment — no plate over the picture, so it reads like
  the same page in another language
- Lines are grouped into paragraphs first, so a paragraph is translated as a paragraph instead of
  one request per line; a list item's bullet is drawn again in front of its translation
- Longer translations run on into the clear space beside them and the blank rows below before
  shrinking; CJK shrinks in place; both stop at 70% and are then cut with an ellipsis
- Dark surfaces get light type automatically, from the pixels around each line

**Capture panel**

- The capture region is drawn by the app, so the shot's screen rectangle is known and the result
  covers exactly where it came from
- **Per-character text selection** using Vision's own character boxes, with drag, double-click for a
  word, ⌘A / ⌘C, and Esc
- **Annotation**: rectangle, arrow, freehand, text and mosaic; a move/edit mode with snapping to
  nearby text lines; undo, redo, clear all, Delete for the selected shape
- Copy text, copy the image, or save as PNG named after the capture time
- The in-place translation window uses the same panel, so a translated shot can be selected,
  annotated and exported the same way

**Quick Capture**

- A separate shortcut (⌥X by default) that either opens the panel, recognizes text straight to the
  clipboard, or copies the image — your choice in Settings → General → Capture

## Features

**Translation Modes**

- **Smart Translation**: Use selected content first, fall back to the clipboard snapshot captured when invoked, or open manual input when both are empty
- **Select & Translate**: Select text in any app, get instant translation in a floating panel
- **OCR Screenshot**: Capture a screen region and translate the recognized text
- **Clipboard Translation**: Translate whatever's on your clipboard
- **Manual Input**: Type or paste text to translate on demand

**Built-in Translation Services**

| Free | API | LLM | System |
|------|-----|-----|--------|
| Google Translate | DeepL | OpenAI | Apple Translation |
| Bing Translate | Baidu | Anthropic | *(macOS 15+, on-device)* |
| Youdao Translate | NiuTrans | DeepSeek | |
| | Caiyun | OpenRouter | |
| | DeepLX | Requesty | |
| | | 智谱 GLM | |
| | | Ollama (local) | |
| | | LM Studio (local) | |

**And More**

- Smart language detection across 14 languages, auto-flips translation direction
- Text-to-speech playback for translated text using Apple's built-in speech synthesis
- Non-activating floating panels that never steal focus from your current app
- 3-tier text grabbing: Accessibility API → AppleScript → Clipboard fallback
- Markdown rendering for LLM results, plus optional rich text capture that keeps formatting and images from apps like Word
- Fully customizable keyboard shortcuts
- Auto-updates via Sparkle

## Requirements

- macOS 15 or later
- Accessibility permission (to read selected text)
- Screen Recording permission (for OCR screenshots)

## Installation

Download the latest `.dmg` or `.zip` from [GitHub Releases](https://github.com/cosZone/MoePeek/releases) and drag `MoePeek.app` into `/Applications`.

To run this fork's build, build from source (see [Build from source](#build-from-source)).

## Usage

On first launch, MoePeek walks you through an onboarding flow to grant the required permissions:

- **Accessibility**: Needed to grab selected text via the Accessibility API
- **Screen Recording**: Needed for OCR screenshot translation

### Default Shortcuts

| Action | Shortcut |
|--------|----------|
| Smart Translation | Not set |
| Translate Selection | `⌥ D` |
| OCR Screenshot | `⌥ S` |
| Quick Capture | `⌥ X` |
| Manual Input | `⌥ A` |
| Clipboard Translation | `⌥ V` |

All shortcuts can be customized in **Settings → General**. Translation services and API keys are configured in **Settings → Services**; Quick Capture behavior is chosen in **Settings → Capture**.

### OpenClip Integration

Use [OpenClip](https://github.com/ganeshmshetty/openclip) to send selected text to MoePeek:

1. Install MoePeek and complete its initial setup.
2. Download [`MoePeek.openclipext.zip`](https://github.com/cosZone/MoePeek/releases/latest/download/MoePeek.openclipext.zip) from the latest release and unzip it.
3. Open `MoePeek.openclipext` with OpenClip and confirm the installation.
4. Select text and choose **MoePeek** in OpenClip. The translation appears in MoePeek using your configured services and target language.

### PopClip Integration

If you use [PopClip](https://www.popclip.app/), you can translate selected text with a single click from the PopClip bar.

**Install the extension:**

1. Make sure MoePeek is installed and running.
2. Download [`MoePeek.popclipext.zip`](https://github.com/cosZone/MoePeek/releases/latest/download/MoePeek.popclipext.zip) from the latest release and unzip it.
3. Remove the quarantine attribute so macOS allows the extension to load:
   ```bash
   xattr -dr com.apple.quarantine /path/to/MoePeek.popclipext
   ```
4. Double-click `MoePeek.popclipext` — PopClip will install it automatically.
5. Select any text in any app → click the **MoePeek** icon in the PopClip bar.

> **Note:** If PopClip shows an error, also make sure MoePeek.app itself has been un-quarantined — see the [FAQ below](#moepeekapp-is-damaged-and-cant-be-opened).

## FAQ

### "MoePeek.app is damaged and can't be opened"

The app is not notarized with Apple, so macOS Gatekeeper may block it. This does not mean the file is corrupted. To fix:

1. Open **Terminal**
2. Run:

```bash
sudo xattr -r -d com.apple.quarantine /Applications/MoePeek.app
```

Then launch the app as usual.

### Onboarding screen doesn't appear / want to re-trigger onboarding

Reset all user preferences to restore the first-launch state:

```bash
defaults delete com.nahida.MoePeek
```

Then relaunch the app.

## Build from source

Requires Xcode and [Tuist](https://tuist.dev) 4.148.3 (pinned in `.mise.toml`; `mise install` sets it up if you use mise).

```bash
cp Configurations/Signing.xcconfig.example Configurations/Signing.xcconfig   # fill in your signing details
tuist install
tuist generate
xcodebuild -workspace MoePeek.xcworkspace -scheme MoePeek -configuration Debug build
```

Run the unit tests (Swift Testing, target `MoePeekTests`):

```bash
xcodebuild test -workspace MoePeek.xcworkspace -scheme MoePeek -destination 'platform=macOS'
```

## Limitations & Alternatives

MoePeek is a personal project rather than a polished, commercial-grade product, and edge cases in
text selection and window handling may remain.

If you need a more robust solution, these apps are excellent:

- **[Clicknow](https://clicknow.ai/)** — feature-rich, actively maintained selection translator
- **[PopClip](https://www.popclip.app/)** — the gold standard for macOS text selection actions, with a rich extension ecosystem

## Contributing

Issues and PRs are welcome. Per the AGPL-3.0 license, derivative works **must also be open source**.

## Acknowledgements

MoePeek was inspired by [Easydict](https://github.com/tisfeng/Easydict) and [Bob](https://github.com/ripperhe/Bob).

Built with:

- [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) by Sindre Sorhus
- [Defaults](https://github.com/sindresorhus/Defaults) by Sindre Sorhus
- [Sparkle](https://sparkle-project.org/) for auto-updates
- [Textual](https://github.com/gonzalezreal/textual) for Markdown rendering

## License

[AGPL-3.0](LICENSE) · Based on [cosZone/MoePeek](https://github.com/cosZone/MoePeek).
