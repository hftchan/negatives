# Film Lab colour research

Status: 28 December 2026. Built into the iPhone, iPad and Android apps as "Film Lab 2" (version 3.5, engine 2.3). The older conversion stays available as "Classic". The newest results are under "Film Lab 2.3"; the sections before it are the history and keep their old numbers.
Everything below was measured unless it is marked **opinion** or **open**.

## Short version

- The old Film Lab (v1) and the first v2 attempt both looked wrong for the same reason: they bent three separate colour curves, one photo at a time.
- Film Lab 2 measures the clear film edge, learns the film from the whole roll, and turns film density into colour with one formula fitted to real film, paper and camera measurements.
- On simulated rolls of films and cameras it had never seen, the average colour error is 5.1 to 5.5 (ΔE2000, lower is better). The first prototype scored 7.1 to 7.6 on the same tests. On deliberately difficult rolls it went from about 10.4 to 6.2–6.7.
- The older app and Gemini's looks scored 13 to 15 in an earlier, similar test.
- On 25 real frames, the colour of the same spot moves by 0.8 when the photo is cropped differently. It moved by 5.2 in v1.
- Against Negative Lab Pro on 48 simulated negatives, with brightness matched, Film Lab 2.3 scores 4.79 and the plug-in 9.95. The best of 339 plug-in settings, tried on 12 of them, scores 8.92 against 4.89. Our constants were tuned with the same simulator, so read the caveats before quoting this.
- Not solved: real skies are still slightly cyan, and stone in evening sun slightly peach.

## Why the old versions looked wrong

| Problem | Effect |
|---|---|
| Only per-channel curves | Each film dye also absorbs some of the other colours. Curves cannot separate that, so colours go muddy. |
| Every photo balanced alone | A big sky or yellow stone is mistaken for a colour cast. Gives purple skies and yellow-green stone. |
| Film base guessed from the brightest part of the picture | Wrong whenever the picture has no truly black area. |
| v2 colour matrix applied before taking the logarithm | Dyes add up in density, not in light, so the correction was in the wrong place. |
| v2 "calibrated" dye matrix | Hand-written, and 2 to 5 times too weak. |
| v2 Frontier, Noritsu and Kodak looks | The same picture with three small constants changed. |

## The method in the app

One C file does the colour on every device: `native/c/film.c`. Its constants are in `film_data.h`, which is not public (see the last section).

1. **Film edge.** The clear edge of the film is found on each scan, skipping the black holder. A photo without a visible edge gets the roll's.
2. **Which film.** A folder is split where the colour of the film edge changes for good. Short runs under 12 photos join their neighbours. On the 336 test scans this found three films.
3. **Density.** `D = -log10(raw / clear edge)`, per channel, on linear sensor values. No white balance or camera profile first.
4. **Roll grey line.** Red and blue are bent onto green, `X = a·(1 - exp(-D/0.12)) + b·D + c·D²`. The line and each photo's own light colour are fitted together, ignoring strong colours. Every photo has the same total weight. Light is allowed to vary more along the daylight-to-lamp direction than across it.
5. **Light.** Three quarters of each photo's own light colour is taken out (half before 2.3). The user can change that from 0 to 100 %.
6. **Density to colour.** A formula with 16 terms (squares, cubes and products of the three densities), fitted on natural colours: sky, leaves, skin, stone, brick and general surfaces, in three kinds of light. There are separate versions for Kodak-type film, Japanese Fujifilm and unknown film. The app picks one from the shape of the grey line.
7. **Look.** "Accurate" uses a gentle tone curve. "Kodak paper" and "Fuji paper" use published curves and dyes of Portra Endura and Crystal Archive. Each paper layer is calibrated so greys stay neutral, as a minilab does, while colours go through the paper's real curves.
8. **One table.** All of it becomes one gain, one curve and one colour table (33 steps on screen, 49 in files), so the existing renderers needed no new shader code.

**Controls:** exposure, contrast, highlights, shadows, blacks; warmth, tint, light correction; warmth in shadows and in highlights; saturation, skies, stone and skin, greens; three looks; Set Grey.

**Storage:** the edit is one line of numbers (31 in the first version, 36 in 2.3, 40 since app version 3.9), the same on every device, with a check number over the ordinary tone curves. If another tool changes those curves, the film print steps aside. The older conversion stays underneath, so older app versions and Lightroom still show a picture.

### First prototype, for the record

It used a 3×3 dye un-mix instead of the 16-term formula, a grey line without the joint light fit, and a "sky guard" that gave blue pixels less weight. The rounds below were run with it.

## How it was tested

**Virtual film lab.** Known colours are exposed onto simulated film, then photographed by simulated cameras over simulated LED backlights. It uses published data for 9 C-41 films, 5 cameras and several lights. The film being tested is always left out of training. It reproduces the published neutral curves within 0.002.

**Real scans.** 336 camera scans made in 2026, linear sensor values. Colour was judged by eye only on the roll the owner chose. There is no colour chart on it, so real photos have no "correct" answer.

An early simulator bug (greys were not grey) made the first two rounds invalid. It was fixed and they were rerun; only rerun numbers appear here.

## Results of the first prototype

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

## Second opinions: what Astra and Neon changed

Two other models (called Astra and Neon here) were asked to break the prototype, propose their own method and then attack each other's. Both wrote their own tests. Films and cameras being tested were hidden from training.

| Question | Outcome |
|---|---|
| Un-mix matrix or 16-term formula? | Formula. Neon had proposed two matrices and gave way: the formula was 1.0 to 1.4 better on rolls. |
| Train on smooth random colours or natural ones? | Natural. Error on natural colours 3.9 → 2.9. Smooth training is slightly better on a colour chart (by 0.3). |
| Light per photo? | Neon's joint fit. On difficult rolls 9.8 → 6.2. Astra gave way. |
| Paper greys? | Calibrated. Neon's raw paper left greys tinted by up to 6.9 and gave way. Neon's final version is also closer to its paper reference (3.8 against 4.6 for my earlier paper model). |
| Reduce colour noise in shadows? | No agreement. Neon measured 22–39 % less. Astra measured softened colour edges and says leave it off. **Not in the app.** |
| Match the X-T4 sensor? | Yes, with stand-ins computed from other cameras. No measured X-T4 data was found. |

Final numbers, on films and cameras hidden from training:

| Method | Astra: normal / difficult | Neon: normal / difficult |
|---|---|---|
| First prototype | 7.59 / 10.55 | 7.10 / 10.32 |
| **Film Lab 2** | **5.47 / 6.17** | **5.11 / 6.71** |

Mistakes that were found in earlier claims: some "hidden" cameras had also been used in training, test colours leaked into one fit, and only one camera data set had been marked non-commercial when all of them are. The numbers above are from the corrected tests. Both sides still use the same kind of simulator, so neither proves how a real roll behaves.

**Tried and rejected:** projecting light onto the daylight line only; rejecting one-colour photos (it caught none of the realistic ones); fixed film presets; a separate camera matrix afterwards.

## Checks on the app's own code

- C against the Python reference: grey line within 0.003, light fit within 0.001. The film edge was found on 76 of 77 frames of the chosen roll, and the one without a visible edge now converts properly too.
- Colour table against the full formula: average difference 0.0014 of full scale in files, 0.0024 on screen. The worst case is 0.07 to 0.08, in very bright saturated colours that are about to clip.
- Speed on the mini PC: 336 photos learned in 0.7 s, one slider step about 4 ms. Phone times come from the self-test.

## Getting everything out of the raw file (Fujifilm X-T4)

Lightroom, and so Negative Lab Pro, sees these files only after Adobe's own conversion of the X-Trans pattern, which is [widely blamed for smeared detail and "worms"](https://blog.thomasfitzgeraldphotography.com/blog/2025/7/the-best-way-to-process-fujifilm-x-trans-files-in-lightroom-in-2025). Our engine reads the sensor itself. This is what was measured on real scans, and what was done about it.

| Question | Measured | What follows |
|---|---|---|
| Was anything lost in the camera? | 14 bit, lossless compression, ISO 160, DR100 on all 336 frames | No. This is the best the camera can do |
| Is black right? | The film holder reads a density over 3 with the file's black level of 1022 | Yes, nothing to correct |
| Stray light | About 0.1 % of the clear film reaches the holder | Too small to matter |
| Is the sensor used fully? | Clear film sits at 35 / 31 / 10 % of full scale (red / green / blue) | About 1.5 stops are left unused. The app now says so |
| Is the backlight even? | Opposite film edges differ by 0.01 to 0.05 density, equally in all colours | A slight brightness slope, no colour cast. Not corrected |
| Are pixels of one colour equal? | Greens that stand alone read 1 to 2 % higher than greens in squares, and a pattern repeats every 12 pixels, most likely the [focus pixels](https://www.neocamera.com/camera/fuji/xt4/review/performance) | Measured from each scan and evened out. The pattern left in the picture falls from 0.35 % to 0.01 % |
| Is the average colour kept? | The usual method (Markesteijn, as in LibRaw) shifts red and blue by 0.2 % | The new one is within 0.01 % |
| How sharp is the scan? | The likeness of neighbouring grains matches diffraction at f/13 to f/18 | f/8 to f/11 acts like that this close to the film. About a third of the fine contrast is lost |

**Scan Detail.** Normally the two missing colours of every pixel are guessed first, and sharpening comes later and amplifies the mistakes. A film scan is softer than the sensor, so nothing has to be guessed: one weighted sum of the 7 x 7 pixels around each place gives its three colours and takes out the blur in the same step (`native/c/xfilm.c`). The weights are fitted on simulated scans with a known answer, are exact on flat colour, and adapt to the average colour of each scan.

| Error against the known film (lower is better) | Detail | False colour |
|---|---|---|
| Markesteijn, 3 passes (before) | 21.7 | 15.2 |
| Scan Detail 70 % (new) | **15.6** | **14.4** |

It also takes less processor time than the 3-pass method. Limits: grain is part of the film, so it gets crisper too. The slider goes down to 0 for that reason. It only works for X-Trans sensors.

**Tone.** Over the 77 chosen frames, 0.04 % of the picture ends pure black and 0.01 % pure white. The darkest tone is typically 20 of 255.

**Colour tables.** Straight lines between the steps of a table always miss a curve on the same side. Taking off a twelfth of the second difference beforehand cuts the average colour error by 44 %: from 0.78 to 0.44 CIELAB units on screen and from 0.36 to 0.20 in files.

## Against Negative Lab Pro

48 raw files of known colours were made with the simulator: Gold 200, UltraMax 400 and Portra 400, two simulated X-T4 sensors, one LED backlight, a real film edge. The unmodified plug-in converted each one at its default settings, with white balance taken from the film edge. Nothing was applied, so no trial conversion was used.

| Method | Straight out | After a grey click | Worst tenth | Best own saturation |
|---|---|---|---|---|
| App v1 | 14.1 | 12.8 | 15.8 | 12.9 |
| Gemini Noritsu | 13.4 | 12.3 | 14.7 | 12.6 |
| Negative Lab Pro | 8.6 | 9.9 | 10.5 | 7.7 |
| First prototype of Film Lab 2 | **6.7** | **5.9** | **8.7** | **6.6** |

The prototype had the lower error on 83 % of the frames.

Caveats:
- The film edge matters a lot. A first run without that white balance gave the plug-in 11.1, which was our mistake and is not a fair number.
- Home advantage: our constants were tuned with the same simulator and with data for these films.
- The plug-in aims for a pleasing picture, not a colour match, and an experienced user would adjust it.
- It converted photo by photo. Ours learned from 14 frames of each roll. The plug-in's roll analysis was not tested.
- It ran in our own stand-in for Lightroom, not in Adobe's program.

## Still wrong

Written for the first Film Lab 2. What 2.3 fixed and what it made worse is under "Film Lab 2.3".

1. **Skies are slightly cyan** on real scans. Hue about 249° in general and 255° with the Kodak version, against an assumed 270–278° for clear daylight. That target is itself a guess, because the real sky was not measured.
2. **Stone in low evening sun is slightly peach.**
3. No shadow colour-noise reduction yet.
4. The two paper looks differ less than people may expect. Much of the difference in raw paper is a grey tint, which a calibrated lab removes.
5. A photo filled with one colour can still mislead the light estimate. Correct Light and Set Grey are there for that.
6. Film family detection separates Kodak consumer film from Japanese Fujifilm. It also calls Ektar and most Pro 400H "Kodak".
7. Fogged, expired and cross-processed film is untested. Black and white is recognised since 2.2 and can still be switched by hand.
8. No real colour chart on film was ever tested. One photo of a chart on the same film, light and camera would settle more than any further simulation.

## Film Lab 2.2, Macro Optics & Sensor Forensics

After testing Film Lab 2 on real scans across masked C-41, unmasked experimental color stock (Harman Phoenix 200), and B&W silver negatives, several physical and platform issues were identified and resolved:

1. **True-EV H&D Inversion (`native/c/film.c`):** Evaluating the inverse H&D lookup table at actual film density `I` (`ev = log2(table(M, I)) - log2(table(M, pivot))` with C1 toe extension) instead of shifting density before lookup cut grey-ramp sRGB error by 4.3x–51x across simulated stocks and eliminated milky shadows (`P1 = 36–50` dropped to `4–13` on dark/night scenes) while holding `0.0%` highlight clipping across all three looks via smooth hue-preserving shoulder roll-off.
2. **ISO 18619 Paper Black-Point Compensation:** Precomputed paper Dmax/Dmin bounds neutralize Kodak Portra Endura and Fuji Crystal Archive dark-veil blue casts strictly in deep shadows without crushing bright saturated highlights, cutting Kodak/Fuji `FixPrint` and `FixGrey` error by `0.54–0.83 ΔE₀₀` while keeping `N = 33` LUT baking fast (~6–9 ms).
3. **Recalibrated Sliders & Universal Stock Classification:** Exposure is calibrated to true `1.0 EV/stop`, Contrast/Highlights/Shadows/Blacks/Whites have smooth `C∞` curves (`blacks < 0` uses a logistic toe to avoid 33³ LUT overshoot), and rolls auto-classify across:
   - **B&W silver negatives** (`chroma < 0.014`, 5.0 EV/D silver-halide curve; 0/77 false positives on color rolls, 4/4 B&W rolls detected),
   - **Unmasked color negatives** (e.g. Harman Phoenix 200, detected via filter-invariant empirical density slope `axis[1] < 0.98`, working both with rebates and borderless, and immune to an 80B cyan backlight filter on masked C-41),
   - **Masked C-41 / ECN-2 / Japanese Fujifilm** (full 16-term dye crosstalk unmixing).
4. **Lens, dust and Scan Detail (`native/c/optics.c`):**
   - **In every app, for finished files** ("Clean up film scans" in the export options, on by default; `nr_clean`): lens colour fringes and dust. The same C code runs on iPhone, iPad, Android and in the Windows converter (`--ca --dust 0.7`). It applies to Film Lab 2 prints from X-Trans cameras. The preview on screen does not show it.
   - **Lens colour fringes:** measured on each photo from its own edges. Worst corner on ten London scans: 0.4 to 2.4 px before, 0.1 to 0.5 px after. Two darker scans had too few edges and one corner came out worse, so photos with under 3,000 usable places (26 MP) are left alone.
   - **Dust and hairs:** only marks on a plain background (sky, wall, water) are repaired. An earlier version was tested on an empty test picture only and claimed no false repairs. On real scans it erased window ledges, clock hands and roof beams. Now the surroundings must be plain and a mark that is part of a pattern is left alone. On eight real scans every repaired mark that was looked at was dust or a hair. Dust on top of busy detail stays, on purpose.
   - **Faulty pixels** are found on each photo on its own (`nr_hot`). A list for the whole roll (`nr_hot_roll`) and evening out the light source from the film edge (`nr_flat_rebate`, `--flat`) exist in the code, but no app uses the first and only the Windows converter offers the second.
   - **Scan Detail** (`nr_xfilm_adaptive`, and Metal on Apple devices) works a little harder in the corners and limits halos beside edges.
5. **Cross-Platform Fixes:**
   - **iOS/iPadOS (`GPUPipeline.swift`, `GPU.swift`):** Fixed Swift `[UInt32].map(Float.init)` resolving to `Float.init(bitPattern: UInt32)` (which zeroed Metal `xfilm_k` black subtraction); fixed `DeviceBudget` so 6 GB Apple6 tablets (iPad Pro A12Z) are not forced into low-RAM conservative mode.
   - **Android 17 (`negatives_jni.cpp`, `HardwareProfile.kt`):** Upgraded 3D LUT uploads to 16-bit unorm (`GL_RGBA16_EXT`) when supported and balanced native threads × export lanes for asymmetric big.LITTLE SoCs while keeping 16 KB ELF page alignment.
   - **Windows 11 / Web (`lrhost/web/`, `lrhost/native/win/negatives_cli.c`):** Added WebGL2 `RGB32F` 3D LUTs, scaled desktop VRAM/RAM caches and reusable WASM worker lanes, plus a native AVX2/FMA multi-threaded CLI (`NegativesCLI-win64.exe`).
6. **Pale yellows close to white:** blue dropped sharply (0.85 to 0.73 and back) along the one line where red equals green. The colour limit now also counts the channels below the brightness. Worst table error for files on 39 London scans: 2.9 before, 0.8 after; on the scan that failed the full check, 99 colours in 100 went from 3.7 to 0.7. Colour scores did not change (5.44 and 5.46).

## Film Lab 2.3: what was wrong with the colours

A user looked at 2.2 prints and said the reds were not red and the tones felt bent. That was right. The scores had missed it, because every test chart was well lit.

**Faults found and fixed**

1. **Dark colours.** The foot of a film's curve squeezes dark colours together. 2.2 treated them as if they were on the straight part, so dark reds went brown and dark blues became up to 78 % too strong. The engine now first works out how much light each layer saw, with a correction fitted to simulated film, and then turns that into colour.
2. **Flat print.** Whites stopped near L* 87. The print curve is steeper and reaches white.
3. **Colour cast.** Only half of a photo's own light was taken out by default, now three quarters.
4. **Strong bright colours** were limited too early and turned pale, reds towards peach.
5. **Strong yellows** were darkened twice (mustard daffodils).
6. **Opaque film holders** were measured as picture. 6 of 12 public sample scans came out deep blue or far too bright. The holder is now recognised as a flat area much darker than film can be. None of 413 scans made without such a holder changed.

**Error by how dark the colour is** (ten colours, Gold 200, UltraMax 400, Portra 400, simulated, ΔE2000)

| Stops under normal | 4 | 3 | 2 | 1 | 0 |
|---|---|---|---|---|---|
| 2.2 | 0.82 | 1.86 | 2.51 | 2.64 | 2.75 |
| 2.3 | 0.21 | 0.76 | 1.41 | 2.28 | 2.70 |

**The controlled test again** (48 simulated negatives, unmodified plug-in at its best standard model)

| | Brightness matched | Greys corrected too | Grey steps |
|---|---|---|---|
| Film Lab 2.3 | **4.79** | **4.61** | **4.12** |
| Film Lab 2.2 | 5.46 | 5.43 | 4.61 |
| Negative Lab Pro, Noritsu | 9.95 | 9.94 | 7.42 |
| Negative Lab Pro, best of 339 settings (12 of the negatives; 2.3 scores 4.89 there) | 8.92 | | |

What did not get better: against one fixed brightness curve 2.3 scores 8.27 and 2.2 scored 7.41, because 2.3 has more contrast on purpose. A medium red in normal light went from 1.9 to 3.4. Some flower and cyan hues stay off, because film records them differently from the eye. The home advantage described under "Against Negative Lab Pro" still applies.

**How the plug-in prints, measured from its pictures only.** Nothing in Film Lab was tuned to them.

| | Contrast (L* per stop) | Colour strength | Darks | Lights |
|---|---|---|---|---|
| Plug-in, standard | 21.2 | 1.23 | bluish (b* −5) | yellowish (b* +6) |
| Film Lab Natural | 21.8 | 0.98 | neutral | neutral |
| Film Lab Film | 22.8 | 1.16 | neutral | b* +4 |
| Film Lab Rich | 24.1 | 1.24 | neutral | b* +3 |

So a true print looks quieter beside the plug-in's. That is taste, and the Film and Rich styles are there for it.

**Old edits.** The first number of a saved print is the engine version. Versions 1 and 2 keep their look exactly (no difference over 96,000 colours). "Use New Colours" moves a photo to version 3. Apps before 3.5 cannot read version 3.

**Lessons for the next change**

- Test dark, bright and very strong colours, not only a chart in good light.
- Look at films and holders other than your own.
- A better average can hide one badly wrong colour, so look at pictures after every change.
- Check the screen as well. Wide-colour laptops often show ordinary photos too strong.

## Version 3.6: sensor dust, highlights, and two ideas that failed

**Sensor dust and faulty pixels** (`tools/roll_sensor_cal.py`, applied by `nr_cal_apply` in `optics.c`). The median over many scans of how much darker a place is than its surroundings makes the pictures cancel out. A spot counts when groups of scans, also from other rolls, agree on it. Edges of the film holder change from frame to frame and are left out for that reason. On 47 scans that took no part in the measurement, darkening at the 19 spots fell from 2.09 % to 0.49 %. An earlier detector took holder edges for dust and was removed.

**Highlights below zero** used to flatten mid-bright skies to about 28 % of their contrast. Every tone above the middle now goes down by the same share. All other sliders and all older recipes give the same numbers as before (270,000 colours compared).

**Dropped: filtering colour noise with brightness as a guide.** On four frames with known colour the error was 14.65 without it and 14.76 with it. The best of 18 other settings reached 14.64.

**Dropped: the dark-colour path for the Kodak and Fuji prints.** Dark colours changed from 3.52 to 3.56 and from 3.93 to 3.77. Normal colours got worse, from 6.80 to 7.27 and from 6.46 to 7.03.

**The scanning lens** bends the long film edges by about 1 pixel in 6,246, less than film curl does. No distortion correction.

## Version 4.0: grain, rolls and light tools

**How much grain reaches the print.** A known pattern was added to the sensor data of real scans, once up and once down, and the two results were subtracted. Green, on four scans for unrelated colours and two for equal colours, joined by the likeness measured between the layers (0.56):

| Pattern size in pixels | 13.3 | 8.0 | 5.7 | 4.4 | 3.6 | 3.1 |
|---|---|---|---|---|---|---|
| Normal | 0.99 | 0.97 | 0.90 | 0.74 | 0.50 | 0.25 |
| **True Grain** | 1.10 | 1.22 | 1.28 | 1.18 | 0.90 | 0.50 |
| Markesteijn, 3 passes | 0.98 | 0.96 | 0.92 | 0.87 | 0.80 | 0.71 |
| What would undo the lens blur and keep out sensor noise | 1.18 | 1.36 | 1.56 | 1.72 | 1.78 | 1.89 |

Around 5 pixels the share of the output that is the true pattern was 87 % (normal) against 70 % (Markesteijn) where the colours agree, and 53 % against 61 % where they do not. In 42 even patches the grain held about 3.5 times the energy of sensor noise. The noise is calculated from a typical 3 to 3.4 electrons per step, and the lens blur from f/13; neither was measured on this camera. Adobe's conversion was not tested.

**True Grain** (`real=1` in the tools text) turns `NR_TEXTURE` off, so grain is sharpened like everything else. It is off unless chosen.

**Even Grain.** Printed grain is steady from about 2.5 stops under to 3 over, doubles at 4.3 under and is five times stronger near clear film (5,565 patches). The slider smooths only the part above the steady level.

**Telling rolls apart.** Colour of the film edge, contrast, the pause between two scans, and the length of a roll. On 100 albums put together at random from real scans (6,485 photos, 195 changes of roll):

| | Changes found | At the exact photo | False | Albums entirely right |
|---|---|---|---|---|
| 3.9.1 | 139 | 109 | 13 | 55 |
| 4.0, colour only | 153 | 120 | 18 | 64 |
| 4.0, with the time of each scan | **179** | **146** | **11** | **84** |

**Screen and file.** On the iPhone simulator every new tool differs by 0.02 of 255 or less on average between screen and file. The Android shader differs by 0.03 to 0.06.

## Limits on what we may claim or ship

- Frontier and Noritsu processing is not public. A look may be "inspired by" them, never "the same as".
- Film and paper data: [spektrafilm](https://github.com/andreavolpato/spektrafilm) by A. Volpato. The code is GPLv3 and is not used. The profiles are CC BY-SA 4.0.
- Camera data: camspec and ssf-data. **All of these sets are CC BY-NC-SA 4.0**, not only the Nikon Z6 as an earlier version of this page said.
- Those two licences cannot be combined in something handed to others, and one forbids commercial use. So the fitted constants stay out of the public repository and public downloads. Builds with them are for the owner's own devices. To publish or sell the app, the constants must be refitted from data with other terms, for example our own measurements.
- Lightroom cannot show the new colours: a DNG carries only the older curves. Use JPEG, HEIC or TIFF for the exact result.
- Negative Lab Pro is run unmodified. We may read its public documentation and compare results on our own scans. We do not decompile it, copy its code or fit our settings to its output.
