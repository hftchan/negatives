# Film Lab colour research

Status: 28 December 2026. Prototype finished; not in the apps yet.
Everything below was measured unless it is marked **opinion** or **open**.

## Short version

- The old Film Lab (v1) and the first v2 attempt both looked wrong for the same reason: they bent three separate colour curves, one photo at a time.
- The new method measures the clear film edge, un-mixes the dyes, and learns one colour line from the whole roll. On simulated rolls with known colours the error falls from about 15 to 6.5 (ΔE2000, lower is better).
- On 25 real frames, the colour of the same spot moves by 0.8 when the photo is cropped differently. It moved by 5.2 in v1.
- The Kodak and Fuji looks are now simulated prints on real paper, not invented numbers.
- Against Negative Lab Pro at its default settings on simulated film: error 8.6 for the plug-in, 6.7 for ours. See the caveats below before quoting it.

## Why the old versions looked wrong

| Problem | Effect |
|---|---|
| Only per-channel curves | Each film dye also absorbs some of the other colours. Curves cannot separate that, so colours go muddy. |
| Every photo balanced alone | A big sky or yellow stone is mistaken for a colour cast. Gives purple skies and yellow-green stone. |
| Film base guessed from the brightest part of the picture | Wrong whenever the picture has no truly black area. |
| v2 colour matrix applied before taking the logarithm | Dyes add up in density, not in light, so the correction was in the wrong place. |
| v2 "calibrated" dye matrix | Hand-written, and 2 to 5 times too weak. |
| v2 Frontier, Noritsu and Kodak looks | The same picture with three small constants changed. |

## The new method

1. **Density from the real film edge.** `D = -log10(raw / clear edge)`, per channel, on linear sensor values. No white balance or camera matrix first.
2. **Dye un-mixing.** `V = U · D`, with a 3×3 matrix whose rows add to 1.
3. **Roll grey line.** Red and blue are bent onto green: `X = a·(1 - exp(-V/0.12)) + b·V + c·V²`. The three numbers per channel are learned from every frame of the roll together, with a robust fit that ignores strong colours. Each frame may also have its own light colour, applied at 50 %.
4. **Sky guard.** Pixels bluer than the roll's normal count less in the fit. Without it, a sunny roll teaches the fit that sky is grey.
5. **Density to light** through an average published C-41 curve.
6. **Exposure and dodge/burn.** One brightness shift, plus local compression when a negative holds more range than paper can show.
7. **Look.** "Accurate" uses a gentle tone curve. "Kodak" and "Fuji" convert to paper exposure, then paper curves, then paper dyes, then sRGB. Greys are kept neutral, as a calibrated minilab does.

Winning settings:

```
U  = [ 1.58296 -0.67100  0.08804 ]   grey line start, red  = [0.08316 1.33959 -0.05832]
     [-0.14158  1.19724 -0.05566 ]                    blue = [0.02944 0.84102 -0.01715]
     [ 0.02693 -0.47450  1.44756 ]   learning strengths    = (0.01, 0.1, 0.5), sky guard 1.0
```

## How it was tested

**Virtual film lab.** Known colours are exposed onto simulated film, then photographed by simulated cameras over simulated LED backlights. It uses published data for 9 C-41 films, 5 cameras and several lights. The film being tested is always left out of training. It reproduces the published neutral curves within 0.002.

**Real scans.** 336 camera scans made in 2026, linear sensor values. Colour was judged by eye only on the roll the owner chose. There is no colour chart on it, so real photos have no "correct" answer.

An early simulator bug (greys were not grey) made the first two rounds invalid. It was fixed and they were rerun; only rerun numbers appear here.

## Results

Error is average ΔE2000. "Straight out" is with no user correction.

| Round | Question | Answer |
|---|---|---|
| 1–2 | Which model shape? | v1 15.2, Gemini 14.4–15.6. A density-domain un-mix plus roll line wins. After one grey click it reaches 5.9; v1 is still at 14.0. |
| 2 | Add a linear camera matrix afterwards? | No. Error rises to about 12. |
| 3 | Learn the line, or use a generic one? | Generic 11.6, learned 7.7, learned but leaning on the generic one 7.4. Perfect knowledge gives 6.4. |
| 4 | Bright skies and underexposure? | Error rises to 7.8–8.4. The sky guard brings it to 6.5, equal to perfect knowledge. |
| 5 | Does knowing the film help? | Hardly, once the roll is learned (Gold 7.1 against 7.2). The wrong film preset without learning gives 19. |
| 6 | Does a simulated X-T4 sensor help? | Not alone (4.9 against 4.8 on the chart). It makes different mistakes, though. |
| 7 | Mix the two corrections? | 20 % is best on the simulated X-T4 (4.38 against 4.77), at almost no cost on whole rolls (6.16 against 6.12). |

**Paper simulation.** Paper exposure is nearly a straight-line function of the straightened negative: error 0.02–0.07 on a spread of about 0.34. That is cheap enough for a phone.

**Film fingerprint.** The test roll is 3 to 4 times closer to Kodak Gold 200 and UltraMax 400 than to Japanese Fujifilm C200 and X-TRA 400. That fits the common belief that US-made Fujifilm 200 and 400 are rebranded Kodak. It cannot separate Gold from Portra.

## Against Negative Lab Pro

48 raw files of known colours were made with the simulator: Gold 200, UltraMax 400 and Portra 400, two simulated X-T4 sensors, one LED backlight, a real film edge. The unmodified plug-in converted each one at its default settings, with white balance taken from the film edge. Nothing was applied, so no trial conversion was used.

| Method | Straight out | After a grey click | Worst tenth | Best own saturation |
|---|---|---|---|---|
| App v1 | 14.1 | 12.8 | 15.8 | 12.9 |
| Gemini Noritsu | 13.4 | 12.3 | 14.7 | 12.6 |
| Negative Lab Pro | 8.6 | 9.9 | 10.5 | 7.7 |
| New | **6.7** | **5.9** | **8.7** | **6.6** |

The new method had the lower error on 83 % of the frames.

Caveats:
- The film edge matters a lot. A first run without that white balance gave the plug-in 11.1, which was our mistake and is not a fair number.
- Home advantage: our constants were tuned with the same simulator and with data for these films.
- The plug-in aims for a pleasing picture, not a colour match, and an experienced user would adjust it.
- It converted photo by photo. Ours learned from 14 frames of each roll. The plug-in's roll analysis was not tested.
- It ran in our own stand-in for Lightroom, not in Adobe's program.

## Still wrong

1. Stone in low evening sun is too pink.
2. The paper looks turn blue sky teal and dull the greens. **Open:** real paper behaviour, or an error in the model?
3. The Kodak and Fuji papers come out nearly identical.
4. Saturated reds and cyans are the worst chart colours (ΔE 10–14).
5. The un-mix is badly pinned down for blue. Two very different matrices score almost the same.
6. Frames with one dominant colour still confuse the per-frame light estimate.
7. Noise: strong un-mixing makes grain in thin negatives stronger. Not measured yet.
8. Fogged, expired or cross-processed film is untested. Black and white needs its own simple path.

## Limits on what we may claim or ship

- Frontier and Noritsu processing is not public. A look may be "inspired by" them, never "the same as".
- Film and paper data: [spektrafilm](https://github.com/andreavolpato/spektrafilm) by A. Volpato. The code is GPLv3; do not copy it into the app. The profiles are CC BY-SA 4.0: numbers derived from them need credit, and derived tables must be shared under the same licence.
- Camera data: camspec and ssf-data. The Nikon Z6 set is CC BY-NC-SA, so leave it out of anything shipped.
- Negative Lab Pro is run unmodified. We may read its public documentation and compare results on our own scans. We do not decompile it, copy its code or fit our settings to its output.
