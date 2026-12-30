# Developing camera scans in Negatives 4.1

## Start with the roll

Keep the scans in capture order in one album. Include some clear film edge when scanning. The app looks for persistent changes in the colour of that edge. For smaller changes it also compares how red and blue respond to density relative to green, how long you paused between two scans, and how many photos fit on a roll. A shutter speed change alone should leave the grouping intact.

Each **Roll** heading has its own colour fit. The film family is an estimate. Similar emulsions, different developers, a changed light source and missing borders can all confuse it. The camera model identifies the scanner. The RAF does not tell the app which film went through the original camera.

On iPhone, press and hold a photo and choose **A New Film Starts Here** to split the album at that frame. The heading menu lets you name the film or join it with the preceding one. Download the section before using **Learn Film Again** for the most complete local measurement. The mini PC can also supply the automatic curves from a larger set of scans.

## Read the roll report

**Roll Report** in the menu of an album says how good the scans are. The mini PC measures every raw file with our own code; no AI and no outside service is asked. It needs about a second per photo the first time and keeps what it measured.

- **Photos**: which scans moved, are out of focus, were not flat or lost the clear film to overexposure, and which negatives you scanned more than once, with the better scan named. Tap a photo to open it.
- **Your Scanning Set-up**: what shows in the whole album, such as a camera that is not parallel to the film, uneven light, a high ISO, or room for more light.
- **Sharpness Across the Camera Picture** and **Dust on the Camera Sensor** show where.
- **Rolls**: sharp scans, light and grain of each roll.

Focus is judged by the film grain, against the rest of the same roll. A report cannot see a photo that was already blurred in the film camera, and "better" means sharper and not clipped, not a nicer picture. `test/report.py` checks the measurements on made-up film.

## Downloads and the address of the mini PC

A download that is cut off goes on where it stopped, also after you pause it, and starts again by itself when the connection is back. Photos take a faster route when there is one (`fast.mjs`) and come straight from the mini PC when there is not.

When the mini PC cannot be reached, the album says so and why. The app remembers the permanent address the mini PC gives it. It uses that one when a temporary address stops working.

## Adjust light and colour

New Film Lab 2 colour conversions start at **Warmth +10**. In **Colour**, choose **Neutral** to remove that preference. For a known grey object, use **Film → Set Grey** and tap the object. Use **Correct Light** to vary how much of the original lighting is neutralised. A warmer preference alone cannot calibrate a scanner.

Use **Highlights** for detail in bright areas, then **Whites** for the brightest end of the print. A fully clipped sensor channel cannot be recovered by a slider. The tone response is specific to Film Lab. In 4.0, Shadows, Whites and Blacks work on the finished print and keep every step, so blacks no longer crush or shift in colour. Edits made before 4.0 keep the old response until you tap **Use New Shadows, Whites and Blacks**.

Earlier edits keep their saved rendering. **Film → Use New Colours** switches the selected conversions to the new tone response and keeps their sliders. For a previous conversion, set **Colour → Warm +10** separately if desired. Use **Learn Film Again** to remeasure the roll. Check the result before applying changes.

## Use the darkroom tools

The **histogram** shows the photo as it prints, inside the crop. The two triangles light up when more than one pixel in a thousand is pure black or white. Tap the histogram to mark those places on the photo.

- **Curve**: one for everything, which keeps colours as they are, and one each for red, green and blue. Tap to add a point, drag it out of the frame to remove it. **Start From** has four ready curves.
- **Colour → Colour Mixer**: hue, saturation and brightness of eight colours.
- **Detail → Sharpen** follows contours and leaves the grain between them alone. **Scan Detail** takes out the blur of the scanning lens.
- **Detail → True Grain** (X-Trans) sharpens the grain together with the picture, closer to what is on the film. Off, grain stays as soft as it was scanned.
- **Detail → Even Grain** calms the parts of a negative that got too little light, which print up to five times grainier. The rest stays as it is.
- **Detail → Contrast Mask** brings large bright and dark areas closer together and keeps small contrast, as a mask under an enlarger does. **Clarity** and **Vignette** are here too.
- **Dodge/Burn**: up to 12 circles, gradients or surroundings that get more or less light. Drag the dots on the photo.

**Undo** and **Redo** cover every change until you apply. Apps before 4.0 keep these settings but show the photo without them.

## Shoot and scan for less grain

- Give negative film more light, not less. Set the meter to half the speed on the box, or measure the shadows. This is our conclusion from the grain measurements, not advice from the maker.
- Do not push the development to save thin negatives of a colour film; it adds contrast, not shadow detail.
- Expose the scan so that clear film is just below clipping, with the same exposure for the whole roll, at base ISO. Leave a strip of clear film in view.

## Check a scan at full resolution

Open the downloaded RAW in **Film Lab 2 → Repair** and zoom in until the full-resolution image has loaded. Small grid pictures and reduced previews cannot show individual sensor repairs. The full-resolution preview and file renderer use the same repair settings.

- **Check this scan** reports mapped corrections, isolated pixel candidates and repairs on the current frame. A candidate is not proof of a faulty sensor.
- **Dust and hairs** repairs small marks in low-detail regions. It can leave marks on faces, fabric and sharp edges to avoid smearing detail. Use **Remove by hand** for what it leaves.
- **Remove by hand** takes out exactly what you point at, faces included. Zoom in, choose **Dust** and tap the mark, or choose **Hair** and tap both ends. Do a curved hair in pieces. The ring shows what is replaced. **Size** is measured on the screen, so zooming in makes it finer. Tap a ring to bring that spot back. The hole is filled with real film from right next to it, so the grain matches. The marks belong to one photo, sync with its edit and appear in the preview and in finished files. A DNG keeps the untouched scan. Older versions of the app keep the marks and show the photo without the repair.
- **Lens colour fringes** corrects channel alignment when there is enough evidence. For both this and dust, **Auto** follows **Clean up film scans** on X-Trans. **Off** and **On** override it per photo. A separate sensor map, when available, still applies.
- **Colour noise** reduces coloured speckles. Leave **Smooth grain** at zero to retain film texture. Raise it gradually if uniform areas still look coarse. On X-Trans, lower **Scan Detail** if the grain looks over-sharpened.
- **Reset repairs** restores the automatic switches and default detail and noise settings. Check any saved output sharpening preference before comparing an exported file.

These changes affect development. The source RAW stays intact. Keep all editing devices on 4.0 or newer when sharing edits made with these controls.
