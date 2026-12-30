# FluidVoice, offline build

This branch (`offline`) is upstream [FluidVoice](https://github.com/altic-dev/FluidVoice) with a small patch so the app
runs fully on your Mac: no analytics, no auto-updates, no uploads, and no model downloads you didn't ask for.
Dictation uses **Cohere v2**, a 2B-parameter speech model that runs on Apple Silicon.

## What's different from upstream

| Change | Why |
|---|---|
| Analytics key removed; feedback and transcription-report uploads throw before any request | Nothing about you or your dictation leaves the Mac |
| Update checks and installs disabled | An upstream release can't replace your build |
| No model-feed refresh at launch or when the model pages open; no diarization download when the Meeting tab opens | No background network traffic |
| Cohere v2 is the default and the first recommendation for the 14 languages it covers | Rated the most accurate of the app's models (by the app and on public ASR leaderboards) |
| Text pasted into other apps stays out of Universal Clipboard | Dictation doesn't sync to your other Apple devices |
| No log file (`~/Library/Logs/Fluid`) unless you turn it on: `defaults write com.FluidApp.app FileLoggingEnabled -bool true`, then relaunch | Logs never hold dictated text, but they do record which apps you dictate into and when |
| Cohere v2 runs one silent warm-up inference while it loads at launch | The ~6 s first-inference cost is paid at launch, not on your first dictation |
| `scripts/offline-setup.sh` | Builds, signs, installs and configures everything from the command line |

The full diff is small: `git diff upstream/main...offline`. Remaining network calls happen only when you act:
downloading another model in Settings, configuring a cloud AI provider, or starting a meeting (speaker diarization model).

## Requirements

- Apple Silicon Mac, macOS 15 or later, 8 GB RAM or more
- **Xcode** (the full app, not just the Command Line Tools). Open it once and accept the license.
- About 5 GB free disk: Xcode packages and build output, plus 1.5 GB for the Cohere v2 model

No Apple ID or paid developer account is needed. The script signs the app with a self-signed certificate it creates in
your login keychain, so macOS keeps your Microphone and Accessibility permissions across rebuilds.

## Build and install

```sh
git clone -b offline https://github.com/zurawiki/FluidVoice.git
cd FluidVoice
./scripts/offline-setup.sh
```

The script:

1. Checks Xcode and downloads Apple's Metal Toolchain if it's missing.
2. Uses your "Apple Development" certificate if you have one; otherwise creates "FluidVoice Local Signing".
3. Builds the Release app with the exact package versions in `Package.resolved`, then signs and verifies it.
4. Installs it to `~/Applications/FluidVoice.app` (set `FLUIDVOICE_INSTALL_DIR` to change).
5. Sets preferences: analytics off, Local API off, debug logging off, Cohere v2 selected, onboarding done.
   If you haven't chosen otherwise in Settings, it also turns off transcript history (kept in a plain SQLite file)
   and FluidMeet with its meeting detection (which reads browser URLs), fixes Cohere v2 to your language instead of auto-detect,
   and pauses playing media (e.g. YouTube) while you dictate.
6. Downloads Cohere v2 once (1.5 GB) from `models.fluidvoice.com` and checks its exact size and SHA-256 against the
   values pinned in the source before installing it. After this the app never needs the network.

Options: `--skip-build` (only preferences and model), `--skip-model`, `--help`.

## First launch (the only clicks)

1. `open ~/Applications/FluidVoice.app`
2. Allow **Microphone** when asked.
3. Turn on **FluidVoice** in System Settings → Privacy & Security → Accessibility, so it can type into other apps.
   On macOS 27.3 this shows several red warnings ("System & App Protection Override"). Every dictation app gets the
   same ones; you are granting it to the app you just built from source.
4. Dictate with the shortcut (default: Right Option). To add a mouse button as a trigger: Settings → Shortcuts → Add shortcut,
   then press the button.

## Optional: prove it's offline

Install [LuLu](https://objective-see.org/products/lulu.html) (`brew install --cask lulu`), approve its network extension,
then in LuLu → Rules add a rule for `~/Applications/FluidVoice.app` with action **Block**, address `*`, port `*`.
Dictate with Wi-Fi on and off. While it runs, `lsof -nP -i -a -p $(pgrep -f FluidVoice.app/Contents/MacOS)` should list
no network sockets.

## Jargon and names

Speech models mangle product names and code words. Add find-and-replace rules in Settings → Custom Dictionary
(for example "side kiq" → "Sidekiq"). Avoid misheard spellings that are real words ("sidekick"): they would be replaced
everywhere.

## Updating

```sh
git pull                      # this branch
./scripts/offline-setup.sh    # rebuilds and reinstalls; the model is kept
```

To pull upstream fixes yourself: `git remote add upstream https://github.com/altic-dev/FluidVoice.git`,
`git fetch upstream`, `git merge upstream/main`, review the diff for new network code, then rerun the script.

## Company Macs

On a managed Mac, check that building and running self-signed apps is allowed by your IT policy. The app needs no admin
rights, no sudo and no system extension; LuLu (optional) does need its network extension approved.

## Uninstall

```sh
rm -rf ~/Applications/FluidVoice.app
defaults delete com.FluidApp.app
rm -rf "$HOME/Library/Application Support/FluidAudio/Models/cohere-asr-v2-2b-coreml"
```

Your transcription history is in `~/Library/Application Support/FluidVoice`; delete it too if you want everything gone.
The signing certificate can be removed in Keychain Access ("FluidVoice Local Signing").
