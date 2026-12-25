# ClinicalAI

iOS app that pairs Meta AI glasses with Claude to draft clinical notes from an encounter
(audio plus exam photos) and to discuss the case afterward. Research prototype.

**Never use real patient information. Simulated encounters only.**

## Quick start (Demo Mode: no glasses, no API key)

You need a Mac with an Xcode version that supports iOS 26.2 (the current deployment target).

1. Clone the repo.
2. Create your local config file (placeholder values are fine for Demo Mode):
   ```
   cp ClinicalAI/Secrets.xcconfig.example ClinicalAI/Secrets.xcconfig
   ```
3. Open `ClinicalAI/ClinicalAI.xcodeproj` and let Swift Package Manager finish resolving.
4. Pick an iPhone simulator, press Run, and tap **Try Demo**.

## Real Mode (needs hardware)

- Meta glasses, paired in the Meta AI app, and a physical iPhone.
- Meta App ID and client token in `Secrets.xcconfig` (ask the project owner; do not commit them).
- Your own Anthropic API key, pasted into the app's Settings (stored in the Keychain).
- Device signing. The project is set to the owner's Apple team and bundle ID, so ask before
  changing signing settings, and do not commit personal signing changes.

## Layout

| Path (under `ClinicalAI/ClinicalAI/`) | What is there |
| --- | --- |
| `App/` | Entry point, mode choice, settings, demo banner |
| `Features/` | Encounter, Notes, Diagnostic (voice consult) |
| `Services/` | Glasses, LLM, Keychain, encryption, demo content |
| `Services/AppServices.swift` | The only place that picks real or mock services |
| `Models/` | Shared data types |

Architecture notes and known SDK pitfalls are in `CLAUDE.md`.

## How we work

- Branch from `main` (`feature/...` or `fix/...`) and open a pull request. No direct pushes to `main`.
- Build and run Demo Mode before asking for review.
- Never commit API keys, tokens or `Secrets.xcconfig`.
