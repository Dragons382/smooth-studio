<p align="center">
  <img src="docs/screenshot.png" alt="Smooth Studio's dark live tuner, showing the default settings and first-launch controls" width="680">
</p>

<h1 align="center">Smooth Studio</h1>

<p align="center"><b>Make the music feel closer on your MacBook.</b></p>

Smooth Studio is a small, native macOS audio processor designed to make music sound clearer, more spacious and more defined on Apple's built-in MacBook speakers. It works with the existing stereo mix from Spotify, Apple Music and other apps; it does not replace Apple's speaker firmware, create true surround sound, or require a virtual audio driver.

The first listener described hearing details in familiar songs that they had never noticed before. Sound preference is subjective, so **try the A/B comparison yourself**. No claims of universal superiority, new studio stems, or Dolby Atmos decoding are made.

## Install with one Terminal command

Requires a modern Mac with Apple Command Line Tools installed. Tested on an Apple Silicon Mac running macOS 27; other MacBook models and macOS versions have not been independently tested. The Core Audio tap API requires macOS 14.2 or later; this build targets current macOS.

```bash
d="$(mktemp -d)" && git clone --depth 1 https://github.com/Dragons382/smooth-studio.git "$d/smooth-studio" && bash "$d/smooth-studio/install.sh"
```

If the Mac asks for developer tools, run `xcode-select --install` and retry after the tools are installed. The installer compiles from inspectable source on your machine, runs its self-test, locally signs the app, and places it in your Applications folder (under your home directory). It never replaces an existing installation without your intervention.

When Smooth Studio opens, click **Start processing**. macOS will ask for System Audio Recording permission on first use. Allow it if you want the app to work. This is separate from microphone and screen capture; Smooth Studio does not require microphone access. The OS controls consent, so some macOS versions or changed app signatures may request permission again. No security settings need to be bypassed.

Optional: enable **Open at login** and **Auto-enable speakers**. Minimizing or closing the window keeps processing running; **Stop / Restore original** restores Apple's direct sound and disables auto processing. Use Command-Q to quit entirely.

## Listen for yourself

1. Turn off your music player's own equalizer, so the effects do not stack.
2. Keep the same system volume. Choose a recording you know well.
3. Click **Match A/B levels**, then toggle **A/B · Hear original** to compare the active effect with the unprocessed signal. Repeat several times. The match is an approximate RMS comparison, not a standardized loudness measurement.
4. Listen for centered vocals, small stereo details, bass texture and whether the volume stays consistent. If the effect feels too bassy or too wide, adjust the sliders.
5. **Restore Smooth Studio** resets the default profile: Bass 15%, Vocal 119%, Stereo 114%, Microdetail 0%, Separation 0%, Vocal Bridge 100%.

Microdetail and Separation are optional experiments. They're off by default because the original listener preferred the steadier sound with them off.

## What the DSP does

| Control | Function |
|---|---|
| Bass texture | Translates some sub-bass into bounded audible harmonics |
| Vocal focus | Adjusts center-channel vocal body and articulation |
| Stereo space | Works in the stereo-side signal, revealing existing spatial detail |
| Microdetail | Optional, short-lived transient lift |
| Separation | Optional, adaptive low-mid masking reduction |
| Vocal bridge | Restores the lower presence region in the center |

No audio is stored, recorded to a file, transmitted, or uploaded. Processing uses public Core Audio taps and in-memory DSP. The app targets the built-in speakers only and returns to direct output for other devices, invalid routes, or timing faults. A linked digital peak guard remains active. The source is available for inspection.

## Reproducible quality benchmark

The default preset was evaluated against unprocessed input on 128 deterministic synthetic mixtures with randomized tone frequencies, amplitudes and phases, two seeds, two sample rates and four categories. Reports compare the known target tones with the original after matching total digital RMS. Positive values mean intended target energy is more prominent at equal RMS; this is a digital clarity proxy, **not** a listening test, acoustic measurement, or industry-standard perceived-quality score.

| Category | Median matched target improvement | Positive cases |
|---|---:|---:|
| Upper center vocal detail | +1.05 dB | 32/32 |
| Lower center vocal detail | +0.85 dB | 32/32 |
| Wide stereo detail | +3.08 dB | 32/32 |
| Detail competing on the same side | +1.81 dB | 32/32 |
| **All categories** | **+1.37 dB** | **128/128** |

Maximum tested output peak: 0.945 of digital full scale; no peak limiting in these 128 cases. This is not a guarantee for all recordings or speaker hardware. The benchmark uses designated frequency bands chosen to test the effect's intended behavior; hearing preferences and real mixes may differ. The second seed is an independent randomized set of the same synthetic test family, not a blinded listener test.

Run the self-test plus the two benchmark sets:

```bash
bash test.sh
```

The reference CSVs are in [tests/](tests/). The installer also runs the built-in DSP self-test.

## Compatibility and privacy

- Locally compiled app, no paid subscription, server, third-party DSP package, or Developer ID needed for the source build.
- macOS privacy controls remain intact. A downloaded prebuilt binary would ideally be Developer ID signed and notarized; this project currently distributes source instead.
- Use moderate listening volume. If you hear static, pumping, or uncomfortable brightness, stop processing and return to direct Apple audio.
- Apple, MacBook, Spotify and Apple Music are their respective owners' trademarks. Smooth Studio is independent and not endorsed by Apple.

## Project status

Experimental first release. Contributions, reproducible tests, and listening reports are welcome. A source distribution license has not yet been selected; do not assume redistribution rights beyond applicable GitHub terms.
