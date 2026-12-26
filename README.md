<p align="center">
  <img src="docs/screenshot.png" alt="Smooth Studio's dark live tuner, showing the three-way comparison, sound controls and ear tuning" width="680">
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

When Smooth Studio opens, click **Start**. macOS will ask for System Audio Recording permission on first use. Allow it if you want the app to work. This is separate from microphone and screen capture; Smooth Studio does not require microphone access. The OS controls consent, so some macOS versions or changed app signatures may request permission again. No security settings need to be bypassed.

Optional: enable **Open at login** and **Turn on with the speakers**. Minimizing or closing the window keeps processing running; **Stop** restores Apple's direct sound and turns off automatic start. Use Command-Q to quit entirely.

## Listen for yourself

1. Turn off your music player's own equalizer, so the effects do not stack.
2. Play a recording you know well and press **1**, **2** or **3** to hear **Original** (untouched), **Classic** (the version 1 sound) or **Studio** (the version 2 engine). **Auto-switch** changes every four seconds so you can just listen.
3. **Auto-switch** and the blind test match all three in loudness (ITU-R BS.1770 weighting), because louder nearly always sounds better at first. The three buttons don't: they play each sound at its real level, and Studio plays as loud as the song cleanly allows.
4. Click **Find my golden ratio**. You compare two hidden versions at a time and pick the better one, and your choices set the sliders. It ends with six blind checks against Original and Classic and tells you honestly if the result could be chance.
5. **Reset sound** returns to the default Studio sound. **Undo ear tuning** goes back to what you had before.

## What the Studio engine does

| Control | Function |
|---|---|
| Fullness | Bass and body, harmonics of notes too low for the speakers, and density: quiet details are held nearer the usual level of each band |
| Warmth | Tilts the whole balance darker or brighter |
| Voice | Lifts singers and lead instruments in the center |
| Width | Cancels sound leaking from each speaker to the opposite ear; the center channel is untouched |
| Smoothness | Dips harsh moments only when they stand out from the rest of the music |
| Air | Opens the top end |
| Song balance | Gently corrects recordings that are unusually dull, boomy or thin |
| Low-volume fullness | Restores bass and body that ears lose at low volume, following the volume keys. The default gives back 62% (1/1.618) of what the ISO 226 hearing curves suggest |

A 5 ms lookahead and a lookahead peak limiter keep peaks clean. In normal listening Studio raises quiet songs by up to 6 dB and eases very loud masters down, aiming for 0.4 dB of average limiting. This adds about 7 ms. The trip through macOS's audio tap adds about 9 ms more (timed end to end with test clicks), so video stays close to in step; if the Mac is too busy for such small chunks, the app moves to bigger ones by itself, up to about 25 ms. The window shows the current delay.

**Texture** is always on: soft 2nd and 3rd harmonics, the kind tape and tubes add, made separately in three bands so instruments roughen each other less. On two full mixes it sits about 25 dB under the music and shifts no band by more than about 0.1 dB. It is deliberate coloration, so Studio is not a neutral sound even with every slider at zero.

**Band channels** are always on: the music is split into bass, body, clarity and air, for the center and the sides separately. Each channel's quiet moments are lifted and added back to the untouched sound, at most 1 part to 1.618, and a slow trim keeps every channel's share of the mix close to where it was. The splits (200, 847 and 3589 Hz) are 1.618 cubed apart. The approach is modeled on how Dolby A noise reduction encoded tape; the code is independent, and Smooth Studio is not affiliated with Dolby.

**Speaker fit** corrects one Mac model, Mac17,8, from test sweeps recorded with that Mac's own microphone. Its speakers were about 4 dB weak around 400 to 800 Hz, so Studio adds 2.5 dB there, and gave mostly distortion near 60 Hz, so the deepest bass is trimmed. A built-in microphone sits next to the speakers, not at your ears, so only these broad findings are used. Other Macs are unaffected.

Measured offline on two full mixes at about -11 to -13 LUFS, with the volume at -25 dB: at matched loudness the Classic peak limiter was active 45 to 70% of the time and the Studio limiter 4 to 5%. In normal listening Studio spends that margin on level and body, so its limiter is active 43 to 62% of the time, though only by about 0.4 dB on average. Studio also changes dynamics on purpose: Fullness and the band channels lift quiet moments. These are engineering measurements, not proof that you will prefer it. That is what the blind check is for.

No audio is stored, recorded to a file, transmitted, or uploaded. Processing uses public Core Audio taps and in-memory DSP. The app targets the built-in speakers only and returns to direct output for other devices, invalid routes, or timing faults. The source is available for inspection: [Engine2.h](Engine2.h) is the sound, [EarTuner.h](EarTuner.h) the blind test, and [AudioLab.m](AudioLab.m) the Classic sound, audio routing and window.

## Reproducible quality benchmark

This benchmark covers the Classic sound. Its preset was evaluated against unprocessed input on 128 deterministic synthetic mixtures with randomized tone frequencies, amplitudes and phases, two seeds, two sample rates and four categories. Reports compare the known target tones with the original after matching total digital RMS. Positive values mean intended target energy is more prominent at equal RMS; this is a digital clarity proxy, **not** a listening test, acoustic measurement, or industry-standard perceived-quality score.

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

## Studio 2.0 benchmark (both speaker-fit modes)

This second, offline benchmark runs the actual playback bus in matched-comparison mode at a simulated output volume of -25 dB. It evaluates the same 64 deterministic eight-tone fixtures through Classic, Studio with generic speaker settings, and Studio with the Mac17,8 fit enabled: 192 engine/case measurements across two seeds, four categories and 44.1/48 kHz. Defaults are taken from the app; six seconds of settling precede each one-second measurement. The input is synthetic and contains no recordings.

| Category (16 cases each) | Classic | Studio generic | Studio Mac17,8 fit |
|---|---:|---:|---:|
| Upper center vocal detail | +1.05 dB | +1.56 dB | +0.99 dB |
| Lower center vocal detail | +0.78 dB | +0.62 dB | +0.54 dB |
| Wide stereo detail | +2.89 dB | +2.18 dB | +1.51 dB |
| Same-side detail | +1.43 dB | +2.45 dB | +1.79 dB |
| **All cases (median)** | **+1.26 dB** | **+1.68 dB** | **+1.13 dB** |
| Positive cases | 64/64 | 64/64 | 64/64 |
| Maximum output sample peak | 0.867608 | 0.970000 | 0.970000 |

Each dB value is the median change in the designated target-tone energy relative to original input after matching total digital RMS. The CSV also records target-to-mask energy ratio, raw RMS and approximate K-weighted level change, maximum actual sample peak (over all seven seconds), and limiting during the final second. No non-finite samples or output peaks above the 0.9701 test tolerance occurred.

The generic Studio engine improves this specific median proxy versus Classic; the Mac17,8 digital correction trades some measured target emphasis for its intended speaker-response compensation. This is not an acoustic frequency-response measurement, a true-peak audit, a full BS.1770 loudness measurement, or evidence of universally better sound. The stationary fixtures do not measure real-music dynamics or long-term adaptation. A volume-matched, preferably blind listening test remains the way to compare sound preference, and calibrated microphones are needed to verify acoustic improvements.

Run the full self-test and both benchmarks with `bash test.sh`, or reproduce Studio's CSVs separately:

```bash
bash tests/studio-benchmark.sh
```

The standalone command writes reports under `build/studio-benchmark/` (or an explicit output directory supplied as its first argument). Reference results: [seed 20261225](tests/studio-seed-20261225.csv), [seed 984731](tests/studio-seed-984731.csv). The new benchmark fails on non-finite samples, ceiling violations, or incomplete case coverage, not on subjective preference or on a negative clarity-proxy value.

## Compatibility and privacy

- Locally compiled app, no paid subscription, server, third-party DSP package, or Developer ID needed for the source build.
- macOS privacy controls remain intact. A downloaded prebuilt binary would ideally be Developer ID signed and notarized; this project currently distributes source instead.
- Use moderate listening volume. If you hear static, pumping, or uncomfortable brightness, stop processing and return to direct Apple audio.
- Apple, MacBook, Spotify and Apple Music are their respective owners' trademarks. Smooth Studio is independent and not endorsed by Apple.

## Project status

Experimental release 2.0. Contributions, reproducible tests, and listening reports are welcome. The software is available under the [Apache License 2.0](LICENSE). Apple and other third-party trademarks are not licensed by this project.
