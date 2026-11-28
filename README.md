# Sound Balancer

English · [Русский](README.ru.md)

Sound Balancer is a macOS menu bar app that levels audio from selected apps or the whole system. It can lift quiet dialogue after a loud scene, smooth out music, or reduce sudden spikes in games.

| Audio processing | App picker |
| --- | --- |
| ![Sound Balancer menu with a preset and four sliders](docs/menu.png) | ![App picker and search field](docs/app-picker.png) |

## Install

Requires macOS 15 or later. The universal build supports Apple Silicon and Intel.

[Download the ZIP and checksum](https://github.com/ZeLebo/sound-balancer/releases/latest)

Install to `~/Applications` without `sudo`. The script checks the ZIP's SHA-256 and verifies the app's code signature. [Read the installer before running it](https://github.com/ZeLebo/sound-balancer/blob/v0.2.3/install.sh).

```sh
curl -fsSL https://raw.githubusercontent.com/ZeLebo/sound-balancer/v0.2.3/install.sh | sh
```

Open Sound Balancer from `~/Applications`. macOS asks for permission when the app first captures audio. The public build is ad hoc signed. Apple notarization is unavailable for that signature. For a ZIP downloaded through a browser, macOS may require first-launch approval in Privacy & Security. It may also ask for audio capture permission again after an update. [How macOS checks downloaded apps](https://support.apple.com/102445)

### Uninstall

Quit Sound Balancer from its menu. This command moves the copy in `~/Applications` to the Trash and keeps your preferences.

```sh
curl -fsSL https://raw.githubusercontent.com/ZeLebo/sound-balancer/v0.2.3/install.sh | sh -s -- uninstall
```

## Use Sound Balancer

1. Click the waveform icon in the menu bar.
2. Choose **Selected apps** and add sources by name or `.app` path. Choose **System audio** to process all audio without maintaining a list.
3. Start playback and choose a preset. The live meters show input and output in dBFS RMS, plus the difference in dB.

Core Audio combines the sources in the selected mode into one stereo mix. One gain control applies to that mix, so music and voices on a call both affect the measured level. To level music on its own during a call, use **Selected apps** and keep the meeting app outside the list. Processing happens in memory, and the result plays through the system output. **Pause** restores the original playback. [Apple's process tap documentation](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)

The menu bar icon shows + when audio is boosted and − when it is reduced. A crossed-out waveform indicates pause.

The interface follows the macOS app language. English and Russian are available.

### Presets

| Preset | Dynamic range | Attack | Hold | Release |
| --- | ---: | ---: | ---: | ---: |
| General | 8 dB | 60 ms | 30 ms | 100 ms |
| Movies / YouTube | 6 dB | 15 ms | 20 ms | 50 ms |
| Music | 10 dB | 90 ms | 100 ms | 550 ms |
| Games | 8 dB | 10 ms | 50 ms | 110 ms |

**General** is the default for new setups. It works for mixed speech and music, with slower attenuation for beats and quick recovery for quiet dialogue. **Movies / YouTube** recovers gain faster for quiet dialogue. **Music** preserves more dynamics and smooths gain changes around beats. **Games** attenuates sudden effects faster. Presets take effect immediately. To change individual settings, use the sliders or number fields and click **Apply**.

The dynamic range setting determines how tightly a 36 dB input spread is compressed. The default target for steady audio is −24 to −16 dBFS RMS, within the available gain. Brief transitions can leave that range. A separate limiter caps sample peaks at −1 dBFS.

## Build and test

Install Xcode Command Line Tools with Swift 6.

```sh
./package.sh
swiftc -O -module-cache-path .build/modules Sources/Leveler.swift Tests/LevelerChecks.swift -o .build/leveler-checks
.build/leveler-checks
```

`package.sh` puts the universal ZIP and checksum in `dist/release/` and the ad hoc app in `dist/public/`. To build with your own signing identity, run `SIGNING_IDENTITY='certificate name' ./build.sh`. Keep the same bundle ID and signing key for updates that should retain the app's identity. [How macOS identifies signed code](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)
