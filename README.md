# Proof

A native macOS menu bar app that proofreads whatever text field you are typing in, in any app, using an LLM. Problems are underlined in place and fixed with one click or Tab. It also replaces the MacBook Pro Touch Bar with a programmable, AI-aware one.

Built as a personal alternative to Grammarly Desktop: faster, cheaper per check, bilingual (English and Italian), and with the choice of a cloud model or a fully local one.

![Swift](https://img.shields.io/badge/Swift-5.10-orange) ![macOS](https://img.shields.io/badge/macOS-14%2B-black) ![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-blue) ![Lines](https://img.shields.io/badge/Swift-~13k%20lines-lightgrey)

## Features

**Proofreading in any app**
- Reads the focused text field through the macOS Accessibility API and checks it after you pause typing.
- Inline underlines on the exact words: red for correctness, blue for clarity, purple for tone. They track scrolling, resizing and reflow.
- Hover for a suggestion card (original, fix, one-line reason). Tab accepts, Esc dismisses, "Always ignore" adds to a personal dictionary.
- A badge on the field with the open issue count, and a full list with "accept all fixes" for apps that don't expose text positions.
- "Check selected text" for apps it can't read directly, such as Google Docs in a browser.

**Look at screen**
- Box any part of the screen (a chart, a spreadsheet, a PDF, an email) and get it explained in a floating card that streams the answer.
- One-tap follow-ups: explain, summarise, key numbers, read the chart, find mistakes, draft a reply, translate. The capture stays attached, so follow-ups are cheaper.

**AI Touch Bar**
- Tap fn to switch between Apple's Touch Bar and Proof's.
- Swipeable, colour-coded widgets: AI rewrites (fix, shorter, clearer, formal, translate, reply), media controls with a seek slider, system stats coloured by real memory pressure, volume and brightness sliders, a two-week calendar strip and a day planner timeline.
- Context-aware: shows labelled actions for the app in front.
- A small arcade of eight Touch Bar games that only run while their page is open.

**Cost and control**
- Live cost per check, daily and monthly totals, and a monthly spending cap that pauses checking when reached.
- On/off, pause, and per-app or per-field disable, all from the menu bar.

## How it works

- **Providers:** Anthropic Claude (default), any OpenAI-compatible endpoint (OpenAI, OpenRouter, LM Studio), Ollama for fully offline use, and Apple's on-device model via the FoundationModels framework when Apple Intelligence is available.
- **Token efficiency:** only paragraphs that changed are sent, cached by hash; the system prompt and tool schema use prompt caching; the sentence still being typed is held back until it ends or you pause. Accepting a fix carries the remaining suggestions over without a new call.
- **Robust edits:** the model returns the exact original text plus surrounding context rather than character offsets. Proof locates the text itself, so suggestions survive edits made while the request is in flight.
- **Guardrails:** language is detected locally and the model is told never to translate; suggestions that touch tickers, numbers, URLs, emails, @mentions or code are discarded.
- **Privacy:** password fields and secure input are never read. Terminals, IDEs and password managers are off by default. API keys live in the macOS Keychain.
- **Touch Bar:** built on `NSTouchBar` with a private-API bridge (`TouchBarSPI.swift`) to present a system-modal bar.

## Requirements

- Apple Silicon Mac with a Touch Bar for the Touch Bar features (proofreading works on any Apple Silicon Mac)
- macOS 14 or later, Xcode Command Line Tools (`xcode-select --install`)
- An Anthropic API key, or Ollama / Apple Intelligence for local use

## Build and run

```bash
git clone https://github.com/amedeocrocii/Proof.git
cd Proof
bash scripts/build.sh
```

The script compiles with Swift Package Manager, assembles and signs `Proof.app`, installs it to `/Applications` and launches it. On first launch, grant Accessibility (System Settings → Privacy & Security → Accessibility), then add a provider in Settings.

Tip: create a local code-signing certificate named "Proof Local Signing" in Keychain Access so macOS keeps permissions across rebuilds. `build.sh` uses it automatically and falls back to ad hoc signing.

## Project structure

```
Sources/Proof/
├── App/          app delegate, menu bar controller
├── AX/           Accessibility: focused-field tracking, text snapshots
├── Check/        check engine, paragraph diffing, text replacement
├── AI/           provider clients (Anthropic, OpenAI-compatible, Ollama, Apple)
├── UI/           underline overlay, suggestion cards, settings window
├── Look/         screen capture, region picker, vision answers
├── TouchBar/     Touch Bar pages, widgets, planner, games
├── Settings/     preferences, hotkeys, usage and cost tracking
└── Onboarding/   first-run permission flow
```

See [CHANGELOG.md](CHANGELOG.md) for the version history.

## License

MIT
