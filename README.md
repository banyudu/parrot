# Parrot

On-device dictation for macOS, powered by [MLX](https://github.com/ml-explore/mlx-swift).

Parrot lives in your menu bar, records speech via a global hotkey, transcribes it locally using Apple Silicon, optionally polishes the text with an LLM, and types the result into whatever app is focused. No cloud, no server — everything runs on your Mac.

## Features

- **100% on-device** — no network required, no data leaves your machine
- **Real-time streaming** — see transcription appear as you speak
- **Guarded LLM polish** — few-shot `tidy` + self-correction prompts with KV cache prefix reuse, `PolishGate` fast-path skipping, and deterministic `PolishGuard` rollback against hallucinations
- **Interference-aware smart hotkey** — hybrid tap-to-toggle + hold push-to-talk (plus dedicated Toggle / Hold modes), rejects modifier chords like `⌘C`/`⌘V`, supports `Esc` cancel with 5-minute recovery
- **Focus-aware delivery & clipboard safety** — never pastes into password fields, keeps Universal Clipboard / clipboard managers clean via `TextPromise`, restores previous clipboard only after the target app reads it
- **Vocabulary & self-learning corrections** — bias Qwen3-ASR with custom terms, browse recent history, and edit mistakes to learn deterministic replacement rules
- **Long-recording segmentation & mic resilience** — automatic silence-based chunking in batch mode, CoreAudio hot-plug/stall recovery, and memory-pressure model offloading
- **Multiple ASR models** — choose from Qwen3-ASR, Parakeet-TDT, or Voxtral-Mini
- **Multilingual** — supports English, Chinese, and auto-detection
- **Menu bar app** — lightweight, stays out of your way
- **In-place auto-updates** — verifies code signature continuity and updates in place without resetting Accessibility permissions
- **Idle offload** — automatically unloads models after inactivity to reclaim RAM

## Requirements

- macOS 14 (Sonoma) or later
- Apple Silicon Mac (M1 or later)

## Installation

### Download

Grab the latest DMG from [GitHub Releases](https://github.com/banyudu/parrot/releases/latest), open it, and drag **Parrot** to your Applications folder.

### Build from Source

```bash
git clone https://github.com/banyudu/parrot.git
cd parrot
make build SIGN_IDENTITY=-   # ad-hoc signing
make install                  # copies to /Applications
```

> **Note:** Building from source requires Xcode 26.3+ with Swift 6.2.

## Usage

1. Launch Parrot — it appears as a waveform icon in the menu bar.
2. On first launch, grant **Microphone** and **Accessibility** permissions when prompted.
3. Hold the **Right Command** key (default hotkey) and speak.
4. Release the key — your transcribed text is typed into the active app.

### Menu Bar Options

| Option | Description |
|--------|-------------|
| **↩ Recover** | Appears for 5 minutes after `Esc` cancel or error to recover audio |
| **History & Correct** | Click recent entries to copy, or edit to auto-learn correction rules |
| **Polish** | Toggle LLM text cleanup on/off |
| **Polish Model** | Switch between `Qwen3-4B (4bit)` and `Qwen3.5-2B (4bit)` |
| **Streaming** | Toggle real-time transcription |
| **Formatting** | Toggle CJK-Latin spacing, omit trailing period, or `<voice>` tags |
| **Vocabulary** | Manage custom terms injected into Qwen3-ASR context |
| **Corrections** | Manage deterministic mishearing replacement rules |
| **Language** | Auto, English, or Chinese |
| **Model** | Switch between ASR models |
| **Hotkey Mode** | Smart (Tap + Hold), Toggle, or Hold (Push-to-Talk) |
| **Check for Updates** | Manually check for a newer version |

### Configuration

Settings are stored at `~/.config/parrot/config.json` and can be edited directly or changed via the menu bar.

| Setting | Default | Description |
|---------|---------|-------------|
| `model` | `Qwen3-ASR-1.7B-bf16` | ASR model to use |
| `hotkeyKeyCode` | `0x36` (Right Cmd) | Hotkey key code |
| `hotkeyMode` | `smart` | `smart`, `toggle`, or `hold` |
| `polishEnabled` | `true` | Enable LLM text polishing |
| `polishModel` | `Qwen3-4B-4bit` | LLM model for polishing (`Qwen3-4B-4bit` or `Qwen3.5-2B-4bit`) |
| `streamingEnabled` | `true` | Enable real-time streaming |
| `idleOffloadMinutes` | `5` | Minutes before offloading models (0 = never) |
| `language` | `""` (auto) | Force language: `en`, `zh`, or `""` |
| `copyToClipboard` | `false` | Copy result to clipboard instead of typing |
| `cjkLatinSpacing` | `true` | Insert spaces between CJK and Latin/digits |
| `omitFinalStop` | `false` | Strip trailing full stop for chat-style output |
| `vocabulary` | `[]` | Custom words/terms passed as Qwen3-ASR context |
| `corrections` | `[]` | Learned `heard -> meant` deterministic replacements |
| `keepHistory` | `true` | Keep the last 100 dictations locally |

## Available Models

### ASR (Speech-to-Text)

| Model | Size | Languages | Streaming |
|-------|------|-----------|-----------|
| Qwen3-ASR-0.6B | 4bit/8bit/bf16 | Multilingual | Yes |
| Qwen3-ASR-1.7B | 4bit/8bit/bf16 | Multilingual | Yes |
| Parakeet-TDT-0.6B-v3 | bf16 | English | No |
| Parakeet-TDT-1.1B | bf16 | English | No |
| Voxtral-Mini-4B | 4bit | Multilingual | Yes |

### Polish (LLM)

The default polish model is `Qwen3-4B-4bit`. It corrects punctuation, removes filler words, and cleans up dictation artifacts while preserving the original meaning and language.

### Shared model cache

Parrot loads ASR and polish models directly from the standard Hugging Face Hub cache,
`~/.cache/huggingface/hub`. Python tools such as `mlx-lm` can reuse the same model
snapshots, including `mlx-community/Qwen3-4B-4bit`, without a second copy of the weights.
Existing complete snapshots work offline; incomplete downloads are resumed through the Hub.

The cache respects `HF_HUB_CACHE` and `HF_HOME`. Use the same settings for Parrot and
your other tools if you override the default. Shell environment variables do not
automatically apply to an app opened from Finder. Sharing the cache saves disk space;
each process still allocates its own inference memory.

## How It Works

1. **Record** — `AVAudioEngine` captures audio from your microphone at 16kHz mono.
2. **Transcribe** — MLX Audio runs the ASR model on-device. In streaming mode, partial results appear in real time.
3. **Polish** (optional) — MLX LM runs a small language model to clean up the raw transcription.
4. **Output** — The result is typed into the focused app via simulated keyboard events, or pasted via clipboard.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and guidelines.

## License

[MIT](LICENSE)
