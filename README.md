# ClinicalAI

iOS app that pairs Meta AI glasses with Claude to draft clinical notes from an encounter
(audio plus exam photos) and to discuss the case afterward. Research prototype.

**Never use real patient information. Simulated encounters only.**

## Quick start (Demo Mode: no glasses, no API key, no config files)

You need a Mac with Xcode 26 or later. The app targets iOS 26.0+.

1. Clone the repo.
2. Open `ClinicalAI/ClinicalAI.xcodeproj` and let Swift Package Manager finish resolving.
3. Pick an iPhone simulator, press Run, and tap **Try Demo**.

That is all. `ClinicalAI/Base.xcconfig` is committed and has working placeholder values, so
a fresh clone builds without creating anything.

## Configuration (optional overrides)

`ClinicalAI/Base.xcconfig` defines `META_APP_ID`, `CLIENT_TOKEN`, `DEVELOPMENT_TEAM` and
`PRODUCT_BUNDLE_IDENTIFIER`, then includes an optional, git-ignored `Secrets.xcconfig`. To
override any of them locally:

```
cp ClinicalAI/Secrets.xcconfig.example ClinicalAI/Secrets.xcconfig
```

and uncomment only the lines you need. Values in `Secrets.xcconfig` win over the defaults.
The defaults for team and bundle ID are the project owner's.

## Real Mode (needs hardware)

- Meta glasses, paired in the Meta AI app, and a physical iPhone.
- Meta App ID and client token in `Secrets.xcconfig` (ask the project owner; do not commit them).
- Your own Anthropic API key, pasted into the app's Settings (stored in the Keychain).
- To run on your own device, set `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` in
  `Secrets.xcconfig`. Do not edit signing in Xcode's UI or commit it.
- The Meta registration callback uses Universal Links tied to the owner's team and bundle ID
  (`.well-known/apple-app-site-association`). With your own bundle ID, the custom URL scheme
  is the fallback; ask the project owner if registration does not complete.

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
- Never commit API keys, tokens, `Secrets.xcconfig` or personal signing changes.
