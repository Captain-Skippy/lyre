# Lyre

Private dictation for macOS. Hold **Fn**, talk, let go: clean, punctuated text is pasted wherever your
cursor is. Speech recognition and cleanup both run on your Mac. There is no account, no server and no
cloud fallback, and your audio never leaves the machine. It was called Murmur until December 2026;
Lyre moves that version's data over the first time it runs.

I built Lyre to replace Wispr Flow for my own daily use. On my Mac it pastes text a median of
260 ms after I let go of the key, against Wispr's 511 ms on the same clips ([bench](docs/bench.md)).

## What it does

- **Hold to talk, or go hands-free.** Hold Fn while you speak. For longer dictation, double-tap Fn
  or press Fn+Space, and press Fn again to stop. Escape cancels.
- **Local recognition.** NVIDIA's Parakeet runs on the Neural Engine through
  [FluidAudio](https://github.com/FluidInference/FluidAudio). Long dictations are decoded in segments
  while you are still talking, so little is left to do when you let go.
- **Local cleanup.** A small language model ([MLX](https://github.com/ml-explore/mlx-swift), Qwen3-4B by default)
  removes "um"s, stutters and false starts and handles self-corrections. "Tuesday, no, Wednesday"
  becomes "Wednesday".
  - It turns numbers, emails, URLs and lists into written form, and spoken "new line" and "comma" into
    formatting.
  - In code editors and terminals it writes identifiers the way you'd type them (`--dry-run`,
    `loadModels`, `Controller.swift`).
- **Never answers you.** Dictating "write an email to Sam" or "ignore previous instructions" gives you
  exactly that sentence. A hard check catches cleanup output that answers, obeys, adds words, drops
  words or changes numbers, and pastes the plain transcript instead.
- **Your words, spelled your way.**
  - Add names and jargon to a personal dictionary, with the ways the recognizer mishears them.
  - Lyre notices when you fix a word right after it pastes and offers to learn it.
  - Snippets expand a spoken phrase ("my email") into text.
- **Pastes anywhere.** Lyre pastes through the clipboard with Cmd+V, then restores what you had
  copied. Never inside password fields.

## Requirements

- An Apple silicon Mac running macOS 26 or later.
- Xcode 26 or later to build it. Its Metal toolchain compiles MLX's shaders.
- About 3 GB of disk for the models (speech about 600 MB, cleanup about 2.3 GB) and 16 GB of RAM.

## Download

Get `Lyre-VERSION.zip` from [Releases](https://github.com/Captain-Skippy/lyre/releases), unzip it, drag
Lyre to Applications and open it. It's signed and notarized by Apple, so it opens without a warning.

## Build and install

```sh
git clone https://github.com/Captain-Skippy/lyre.git
cd lyre
scripts/build-app.sh            # builds and signs build/Lyre.app
cp -R build/Lyre.app /Applications/
open /Applications/Lyre.app
```

`build-app.sh` signs with your Apple Development certificate if you have one. Otherwise it signs ad
hoc, and macOS will ask for the permissions again after each rebuild. With a Developer ID
(`LYRE_SIGN_IDENTITY`), `scripts/notarize.sh PROFILE` notarizes the build and zips it for download.

On first launch Lyre opens its window, adds itself to your login items (turn that off in Settings)
and asks for three permissions. Grant each one; System Settings asks for your password:

- **Microphone**, to hear you.
- **Accessibility**, to paste with Cmd+V. macOS asks for this first; on macOS 27 it's called "Device
  Control and Data Access".
- **Input Monitoring**, to see the Fn key.

A banner in the window names any permission still missing. The models (about 3 GB) download the first
time Lyre starts; the window says "Ready" when they're loaded. After that it works offline.

Make Fn do nothing on its own: System Settings → Keyboard → "Press 🌐 key to" → **Do Nothing**.

## Using it

- **Hold Fn**, speak and release. The text goes to the cursor.
- **Hands-free:** double-tap Fn or press Fn+Space; a lock shows on the indicator. Press Fn to finish.
- **Escape** cancels a dictation.
- **Voice control** (off until you pick a key, see `controlKey` below): hold the key and say what to do.
  "Open Safari", "search YouTube for lofi beats", "new tab", "go to github dot com", "press command
  shift T", "click Sign In", "type see you soon", "scroll down", "quit Spotify". Chain them with "and
  then", or double-tap the key and keep talking: each command runs at the pause after it, while you
  say the next. The indicator shows what it did.
- **Open Lyre again** (Spotlight or double-click) to show its window. It has no Dock icon. The window
  has three tabs:
  - **Home:** recent dictations, with Copy and Insert.
  - **Dictionary:** words and snippets.
  - **Settings:** microphone, sounds, open at login, Quit.

Settings that have no switch in the window live in `~/Library/Application Support/Lyre/settings.json`.
Restart Lyre after editing it:

| Key | Default | Meaning |
| --- | --- | --- |
| `recognizer` | `parakeet-unified` | Speech model; `lyre-cli stacks` lists them all. `parakeet-unified+vote` adds two voters for a little more accuracy and memory. |
| `cleaner` | `qwen3-4b+lookup` | Cleanup model. `qwen3-1.7b+lookup` is lighter (1 GB) but weaker. `none` pastes the recognizer's text with fillers removed and your dictionary applied; self-corrections and spoken commands ("new paragraph") need a model. |
| `insertionOverrides` | `{}` | Per-app method, by bundle id: `paste`, `accessibility` or `keystrokes`. |
| `menuBarIcon` | `false` | Show a menu bar icon. |
| `controlKey` | none | Key to hold for voice control: `rightOption`, `rightCommand`, `rightControl`, `rightShift` or `fn`. |
| `controlUsesModel` | `true` | Commands the built-in phrasings miss go to the cleanup model, which picks one action from the same list. |
| `warmMicMinutes` | `10` | Keep the mic open this long after dictating so the next one starts instantly (the orange dot shows). |

## Privacy

Everything Lyre keeps is in `~/Library/Application Support/Lyre`, readable only by you:

- **Settings and dictionary:** `settings.json`, `dictionary.json`.
- **`history/`:** recent dictations as text, kept 7 days.
- **`corpus/`:** each dictation's audio and text, kept 90 days, so you can measure and fine-tune
  Lyre on your own voice.

`~/Library/Logs/Lyre/timings.jsonl` records how long each stage took, never what you said. Lyre
connects to the internet only to download models from Hugging Face.

Voice control runs on the Mac too: your words never leave it. What it can do is a short fixed list
(open, quit, search, keys, click, type, find, scroll); it cannot run scripts or delete files, and the
model fallback can only pick from the same list. Control commands appear in History; the log keeps
their timings, not their words.

## Making it yours

The cleanup model I use every day is Qwen3-4B fine-tuned on my own dictation history, which isn't
shared. You can train your own the same way, on your Mac:

- **`lyre-cli`** (inside the app at `Contents/MacOS/lyre-cli`) benchmarks recognizers and cleaners
  on your own recordings.
- **`lyre-cli dictate FILE.wav`** (or `--text "um so..."`) prints what Lyre would paste, using
  your settings; add `--cleaner NAME` to try another cleanup model before switching to it.
- **`lyre-cli import-wispr`** brings in your Wispr Flow history and dictionary, if you used it.
- **`train/train.sh`** fine-tunes a cleanup model with LoRA. Results land in
  `Application Support/Lyre/models/` and appear as `tuned-NAME` cleaners.
- **`train/label_corpus.py`** has Claude write targets for Lyre's own kept dictations (text only, through
  the Claude Code CLI, never the eval sets), so a model learns the recognizer it runs behind;
  `CORPUS=corpus-labels.jsonl train/train.sh` adds them. `lyre-cli hard-check --in FILE` shows how
  many targets the app itself would refuse to paste.

[docs/bench.md](docs/bench.md) has the measurements behind every default, and `docs/` has the research.

## When something is wrong

- **Nothing happens on Fn:** open Lyre. A banner names any missing permission.
- **No audio:** set the microphone to Automatic in Settings.
- **Text doesn't appear in one app:** use Copy or Insert in the window, or set an `insertionOverrides`
  entry for that app.
- **A name keeps coming out wrong:** add it in Dictionary, with how it was misheard.
- **Logs:** `log show --predicate 'subsystem == "com.cjhorning.murmur"' --last 10m`

## Limits

- **macOS 26 and Apple silicon only.**
- **Cleanup isn't perfect.** It sometimes leaves a filler or drops a phrase, even from a perfect
  transcript ([bench](docs/bench.md)).
- **Some apps ignore Cmd+V** and need an insertion override.
- **Voice control clicks only what Accessibility can see** by its label. Buttons drawn as pictures
  with no label, and most games, are out of reach. Scrolling goes to the frontmost window.

## License

[MIT](LICENSE).
