# Developing camera scans in Negatives 3.9

## Start with the roll

Keep the scans in capture order in one album. Include some clear film edge when scanning. The app looks for persistent changes in the colour of that edge. For smaller changes it also compares how red and blue respond to density relative to green. A shutter speed change alone should leave the grouping intact.

Each **Roll** heading has its own colour fit. The film family is an estimate. Similar emulsions, different developers, a changed light source and missing borders can all confuse it. The camera model identifies the scanner. The RAF does not tell the app which film went through the original camera.

On iPhone, press and hold a photo and choose **A New Film Starts Here** to split the album at that frame. The heading menu lets you name the film or join it with the preceding one. Download the section before using **Learn Film Again** for the most complete local measurement. The mini PC can also supply the automatic curves from a larger set of scans.

## Adjust light and colour

New Film Lab 2 colour conversions start at **Warmth +10**. In **Color**, choose **Neutral** to remove that preference. For a known grey object, use **Film → Set Grey** and tap the object. Use **Correct Light** to vary how much of the original lighting is neutralised. A warmer preference alone cannot calibrate a scanner.

Use **Highlights** for detail in bright areas, then **Whites** for the brightest end of the print. A fully clipped sensor channel cannot be recovered by a slider. The tone response is specific to Film Lab.

Earlier edits keep their saved rendering. **Film → Use New Colours** switches the selected conversions to the new tone response and keeps their sliders. For a previous conversion, set **Color → Warm +10** separately if desired. Use **Learn Film Again** to remeasure the roll. Check the result before applying changes.

## Check a scan at full resolution

Open the downloaded RAW in **Film Lab 2 → Repair** and zoom in until the full-resolution image has loaded. Small grid pictures and reduced previews cannot show individual sensor repairs. The full-resolution preview and file renderer use the same repair settings.

- **Check this scan** reports mapped corrections, isolated pixel candidates and repairs on the current frame. A candidate is not proof of a faulty sensor.
- **Dust and hairs** repairs small marks in low-detail regions. It can leave marks on faces, fabric and sharp edges to avoid smearing detail. Use **Remove by hand** for what it leaves.
- **Remove by hand** takes out exactly what you point at, faces included. Zoom in, choose **Dust** and tap the mark, or choose **Hair** and tap both ends. Do a curved hair in pieces. The ring shows what is replaced. **Size** is measured on the screen, so zooming in makes it finer. Tap a ring to bring that spot back. The hole is filled with real film from right next to it, so the grain matches. The marks belong to one photo, sync with its edit and appear in the preview and in finished files. A DNG keeps the untouched scan. Older versions of the app keep the marks and show the photo without the repair.
- **Lens colour fringes** corrects channel alignment when there is enough evidence. For both this and dust, **Auto** follows **Clean up film scans** on X-Trans. **Off** and **On** override it per photo. A separate sensor map, when available, still applies.
- **Colour noise** reduces coloured speckles. Leave **Smooth grain** at zero to retain film texture. Raise it gradually if uniform areas still look coarse. On X-Trans, lower **Scan Detail** if the grain looks over-sharpened.
- **Reset repairs** restores the automatic switches and default detail and noise settings. Check any saved output sharpening preference before comparing an exported file.

These changes affect development. The source RAW stays intact. Keep all editing devices on 3.9 or newer when sharing edits made with these controls.
