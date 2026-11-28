# Sound Balancer

English · [Русский](README.ru.md)

Level quiet dialogue, soften loud scenes, or equalize music from the macOS menu bar. Give each app its own dynamics and EQ presets, or use one set of controls for the whole system. Audio is processed locally.

[Download v1.0.0](https://github.com/ZeLebo/sound-balancer/releases/tag/v1.0.0) · [Install](#install) · [Quick start](#quick-start)

| Dynamics and per-app presets | Five-band EQ with live spectrum |
| --- | --- |
| [![Dynamics settings, level meters, and separate preset menus beside each app](docs/menu.png)](docs/menu.png) | [![Vertical EQ controls over five live output spectrum bands](docs/equalizer.png)](docs/equalizer.png) |

Screenshots show the menu with example sources and levels.

## Install

Requires **macOS 15 or later**. The universal app supports Apple Silicon and Intel. Download the ZIP from the [latest release](https://github.com/ZeLebo/sound-balancer/releases/latest), or install to `~/Applications` without `sudo` using the [installer](https://github.com/ZeLebo/sound-balancer/blob/v1.0.0/install.sh). It verifies the ZIP's SHA-256 and the app's code signature.

```sh
curl -fsSL https://raw.githubusercontent.com/ZeLebo/sound-balancer/v1.0.0/install.sh | sh
```

Open Sound Balancer from `~/Applications` and grant audio recording access when macOS asks. The public build is signed ad hoc and has no Apple notarization. macOS may require first-launch approval for a ZIP downloaded through a browser and may ask for capture permission again after an update. [How macOS checks downloaded apps](https://support.apple.com/102445)

### Uninstall

Quit Sound Balancer from the menu bar. The command moves the app to the Trash and keeps your preferences.

```sh
curl -fsSL https://raw.githubusercontent.com/ZeLebo/sound-balancer/v1.0.0/install.sh | sh -s -- uninstall
```

## Quick start

1. Click the waveform in the menu bar. Choose **Selected apps** and [add your sources](docs/app-picker.png), or choose **System audio** to process the full mix.
2. In **Selected apps**, choose **Dynamics** and **EQ** separately beside each app. **Default** follows the settings in the main panel.
3. To create a preset, adjust the sliders in the **Dynamics** or **Equalizer** tab, then choose **Save as preset…**. The name appears in the corresponding app menu. Use **Apply** to update the main settings.

| To… | Dynamics | EQ |
| --- | --- | --- |
| Level movie dialogue | Movies / YouTube | No processing |
| Change the tone of music | No processing | Bass boost |
| Level and equalize speech | General | Voice clarity |
| Pass an app's sound through | No processing | No processing |

The input and output meters show **dBFS RMS**. **Change** is their difference in dB. The EQ tab shows the output spectrum behind the faders. The menu bar icon shows **+** when sound is boosted, **−** when it is reduced, and a crossed-out waveform when paused. **Pause** restores original playback.

## Audio controls

**Dynamics** levels steady audio and limits sample peaks to −1 dBFS. The default target is −24 to −16 dBFS RMS. Short transitions can fall outside that range.

| Preset | Dynamic range | Attack | Hold | Release |
| --- | ---: | ---: | ---: | ---: |
| General (default) | 8 dB | 60 ms | 30 ms | 100 ms |
| Movies / YouTube | 6 dB | 15 ms | 20 ms | 50 ms |
| Music | 10 dB | 90 ms | 100 ms | 550 ms |
| Games | 8 dB | 10 ms | 50 ms | 110 ms |

**Equalizer** has vertical faders at 100 Hz, 300 Hz, 1 kHz, 3 kHz, and 8 kHz. Each band adjusts from −12 to +12 dB. With dynamics off, EQ boosts reserve fixed playback headroom.

Selected apps are processed independently. **System audio** applies one set of controls to the stereo mix. Core Audio process taps capture outgoing audio for in-memory processing and playback through the system output. The menu follows the app language on macOS and supports English and Russian. [Apple's process tap documentation](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)

## Build from source

Install Xcode Command Line Tools with Swift 6, then run:

```sh
./package.sh
```

The app is in `dist/public/`, and the ZIP and checksum are in `dist/release/`. To build with your own signing identity, run `SIGNING_IDENTITY='certificate name' ./build.sh`. [How macOS identifies signed code](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)
