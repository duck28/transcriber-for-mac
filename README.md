<p align="center">
  <img src="Resources/Branding/transcriber-logo.png" width="96" alt="Transcriber for Mac">
  <h1>Transcriber for Mac</h1>
  <p>A native macOS app that transcribes system audio, microphones, audio/video files, and YouTube videos completely on-device, with word-timed subtitles and local AI tools.</p>
</p>

<p align="center">
  <a href="https://github.com/duck28/transcriber-for-mac/releases/latest"><img src="https://img.shields.io/github/v/release/duck28/transcriber-for-mac?style=flat-square" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/Platform-macOS%2014.4%2B%20(Apple%20silicon)-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.4+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License"></a>
  <a href="https://transcriber.rollando.dev"><img src="https://img.shields.io/badge/Website-transcriber.rollando.dev-3f6e8c?style=flat-square" alt="Website"></a>
  <a href="https://github.com/duck28/transcriber-for-mac/wiki"><img src="https://img.shields.io/badge/Docs-Wiki-5c6bc0?style=flat-square" alt="Wiki Docs"></a>
</p>

<p align="center">
  <a href="https://github.com/sponsors/duck28"><img src="https://img.shields.io/badge/Sponsor-GitHub-ea4aaa?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="GitHub Sponsors"></a>
  <a href="https://buymeacoffee.com/rollando"><img src="https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black" alt="Buy Me a Coffee"></a>
</p>

<p align="center"><img src="assets/demo.gif" alt="Transcriber for Mac demo" width="840" /></p>

## What is Transcriber for Mac?

**Transcriber for Mac** is a native Swift + SwiftUI transcription app that captures whatever your Mac is playing (calls, meetings, videos, podcasts), any microphone, recorded audio/video files, or YouTube videos — running speech recognition 100% locally so your audio never leaves your Mac.

There is also a matching Windows version, **[Transcriber for Windows](https://github.com/duck28/transcriber-for-windows)**, that looks and works the same way.

## Key Features

- **System Audio & Microphones Without Screen Recording:** Captures system audio via a Core Audio process tap (no Screen Recording permission needed) or any connected microphone/audio interface.
- **Apple Speech & On-Device Whisper (Core ML):** Switch between Apple's on-device `SFSpeechRecognizer` and OpenAI's Whisper via WhisperKit (great for Swiss German and dialects), with custom Hugging Face models, Neural Engine/GPU/CPU compute preferences, and a personal recognition glossary.
- **Files, Voice Memos & YouTube:** Drop or import audio/video files, or import YouTube videos via captions or local audio transcription (`yt-dlp`). Optionally save recordings alongside transcripts as `.m4a`.
- **Narrator Mode & Video Editor Subtitles:** Turn voiceovers into word-timed subtitles and export to **SubRip (`.srt`)**, **WebVTT (`.vtt`)**, or **Final Cut Pro (`.fcpxml`)** with direct **Open in Final Cut Pro** support.
- **Local AI & Speaker Labels:** Connect to a local [Ollama](https://docs.ollama.com/quickstart) instance (`127.0.0.1`) for source-cited meeting notes, Q&A across a transcript or your entire transcripts folder, cleanup, and translation — plus optional local `sherpa-onnx` speaker diarization.
- **Transcript Folder Sidebar, Auto-Save & Menu Bar:** Browse, organize, rename, and open `.txt`/`.md` transcripts in the expandable sidebar, auto-save every segment to `~/Documents/Transcriber`, and control recording from the optional menu bar item.

## Download & Install

Requires **macOS 14.4 or later** on **Apple silicon (M1 or later)** (Intel Macs can [build from source](https://github.com/duck28/transcriber-for-mac/wiki/Building-from-Source)).

1. Download `Transcriber-<version>-mac-arm64.dmg` from the [latest GitHub Release](https://github.com/duck28/transcriber-for-mac/releases/latest).
2. Open the `.dmg` and drag **Transcriber** to **Applications**.
3. Optionally verify build provenance with the GitHub CLI:
   ```bash
   gh attestation verify Transcriber-<version>-mac-arm64.dmg --repo duck28/transcriber-for-mac
   ```

> **First-launch note (Gatekeeper):** Release builds are ad-hoc signed and not notarized with an Apple Developer ID. On first launch, click **Done**, then open **System Settings → Privacy & Security** and click **Open Anyway** (or run `xattr -dr com.apple.quarantine /Applications/Transcriber.app`). Because the signature is ad-hoc, macOS may ask for audio/speech permissions again after updates.

## Documentation

Full technical documentation lives in the GitHub Wiki:

- [Wiki Home](https://github.com/duck28/transcriber-for-mac/wiki) — Overview and links
- [Architecture](https://github.com/duck28/transcriber-for-mac/wiki/Architecture) — Core Audio tap, Apple Speech/WhisperKit, Local AI, diarization, and code layout
- [Building from Source](https://github.com/duck28/transcriber-for-mac/wiki/Building-from-Source) — Prerequisites, `build.sh`, and local signing identity
- [Development & Testing](https://github.com/duck28/transcriber-for-mac/wiki/Development-and-Testing) — Swift/Python tests, CI, and attested releases

## Support

If Transcriber saves you time on calls, videos, or notes, consider supporting its independent development:

- **GitHub Sponsors:** [github.com/sponsors/duck28](https://github.com/sponsors/duck28)
- **Buy Me a Coffee:** [buymeacoffee.com/rollando](https://buymeacoffee.com/rollando)

## License

Licensed under the [MIT License](LICENSE).
