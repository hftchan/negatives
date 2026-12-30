<img src="assets/icon.svg" width="64" height="64" alt="">

# Negatives

Created in [T3 Code](https://t3.codes).

Negative Lab Pro and Lightroom on an iPhone 15 Pro and an iPad Pro, without Windows.

**Download:** [Negatives.ipa](https://github.com/hftchan/negatives/releases/latest/download/Negatives.ipa) · [NegativesTest.ipa](https://github.com/hftchan/negatives/releases/latest/download/NegativesTest.ipa) (tests itself and keeps a log)

You need your own copy of Negative Lab Pro and a computer at home that serves it to your phone (see Set up). None of the plug-in is in this project or in the apps. On the first start the app asks for that computer's address. Not made by or connected to Negative Lab Pro or Adobe.

| Job | How |
|---|---|
| Edit photos | Lightroom for iOS |
| Convert film negatives with Negative Lab Pro | The Negatives app (LiveContainer), or a page in Safari. It saves finished photos, or a DNG that Lightroom opens |
| Development | T3 Code over Tailscale |
| Full desktop Lightroom, if ever needed | Stream it from the laptop: `stream-host.ps1`, then Moonlight on the phone |

## How it works

Lightroom plug-ins are Lua programs. This project runs your unmodified copy of the plug-in and supplies the parts of Lightroom it calls. The app (`lrhost/native`) is a normal iPhone app, with no web page inside:

- `c/`: raw files (LibRaw), Lua, ImageMagick, JPEG XL and the picture maths, on all processor cores
- `engine/`: Swift. Lightroom's side of the plug-in, camera profiles, film looks, the DNG writer. It also builds and runs on Linux, for tests
- `app/`: SwiftUI screens and a Metal preview. The plug-in's window is rebuilt from the iPhone's own controls
- `web/lrsdk.lua` and `web/host.lua`: Lightroom's plug-in functions, rewritten; shared with the page

It exports JPEG, HEIC, PNG, TIFF, JPEG XL, AVIF and DNG, with quality, bit depth, colour space, size and sharpening, to Photos, Files or another app.

`lrhost/web` is the same idea as a page for Safari, with the C parts compiled to WebAssembly and a WebGL preview.

Colours are close to Lightroom's, not identical. For Lightroom's own rendering, export a DNG.

## Set up

```sh
cd lrhost
sh prepare.sh "Install Negative Lab Pro v3.1.1.exe"   # your own copy, needs Docker and 1.2 GB
systemd-run --user --unit lrhost -p Restart=on-failure -p MemoryMax=1G node "$PWD/serve.mjs" ~/.local/share/lrhost/config.json
```

The service is gone after a reboot: run the last line again. The app needs it the first time, and to back up settings.

### The app

Install [Negatives.ipa](https://github.com/hftchan/negatives/releases/latest/download/Negatives.ipa) with [iLoader](https://iloader.app) (plug the device into a computer and choose Import IPA), with SideStore, or in LiveContainer. LiveContainer needs a signing certificate; without one every app in it closes at once. The app needs iOS or iPadOS 17. On the first start it asks for the address of your computer (its Tailscale address, such as `http://100.1.2.3:8790`, or an https address, see Sync), fetches your plug-in once, and from then on works without it. If picking photos does nothing, turn on Fix File Picker in LiveContainer's settings for the app.

Building it needs a Mac with Xcode; GitHub's do (`.github/workflows/native.yml`):

```sh
native/deps.sh iphoneos libs                 # the C libraries, about 10 minutes, once
native/build.sh iphoneos libs ask '' out     # out/Negatives.ipa
```

### Sync

Every device with the same address has the same rolls, edits, versions, presets and export settings. It happens by itself when the app opens and after each edit; the newest edit of a photo wins. Your originals are copied to your computer once.

A roll from another device shows its small pictures at once. Its originals are fetched when you open it; rolls above 1.6 GB ask first, and a tap on one photo fetches just that one. *Remove Downloads Only* frees the space again. Deleting a roll deletes it on all devices, and `serve.mjs` keeps the originals in `sync/trash`. Nothing empties that folder by itself.

The computer takes no new photos once they would leave less than 5 GB free on its disk; the app then says so, and edits still sync. Set `"keepFreeGB"` in `config.json` for another limit.

To sync without Tailscale on the phone, set `"publicPort": 8791` in `config.json` and publish that port with Tailscale Funnel (`tailscale funnel --bg --https=10000 http://127.0.0.1:8791`). The address is then `https://<machine>.<tailnet>.ts.net:10000/<token>`, with the token the server wrote next to its settings. Whoever has the address has your photos: keep it private.

An earlier version, a web page inside a small app, can be built on Linux: `ios/build.sh http://100.1.2.3:8790`.

### The self-test app

NegativesTest.ipa installs next to the real app and starts by itself. It runs 35 checks covering loading, syncing with the mini PC as two devices would, preview against reference, zoom speed, the plug-in's window, every export format, saving to Photos, a roll of 36, and working in the background. It compares the converted preview on the GPU and CPU before cancelling the trial edit. This checks internal consistency. Exact Lightroom colour matching requires an independent reference. It adds six test pictures to Photos. When it asks, go to the Home Screen for half a minute. If iOS stops it, open it again and it goes on.

Its report arrives in `~/.local/share/lrhost/reports/`. `native/sim.sh` runs the same steps in the iPhone and iPad simulators, over a Tailscale-style address or https, with a stand-in for the plug-in (`native/test/standin.lua`), and takes a picture of every screen.

### Safari

Open `http://100.1.2.3:8790`. Loading stops when you switch to another app, which the app is built to avoid.

For a home-screen app that also works offline and can share straight to Lightroom, the page needs HTTPS:

```sh
sudo tailscale serve --bg --https=8444 http://100.1.2.3:8790   # undo: sudo tailscale serve --https=8444 off
```

Then open `https://<your machine>.<your tailnet>.ts.net:8444` and choose Share > Add to Home Screen.

## Use

Tap + and pick raw photos: they become a roll. Open a photo → Crop to the picture → Border: tap the clear film edge → Convert → adjust → Apply → Export.

Batch exports adjust concurrency as memory, temperature and Low Power Mode change. These limits leave the selected export size, bit depth and colour processing intact.

Crop and Border can be used for the whole roll at once. Hold the photo to see the negative. Rolls and edits stay in the app until you delete them.

Roll Analysis stops with a question when exposures differ a lot. That is the plug-in's own check: use one roll per film.

Enter the licence under Settings > Licence and Plug-in Settings. It counts as one of the licence's two computers.

## Limits

- Raw files only. Apple ProRAW does not work.
- The camera needs a supported Negative Lab Pro profile. The tested offline pack has 1,130 entries, including 1,122 supported RGB profiles and eight unsupported four-channel profiles.
- The plug-in's files, licence and settings stay in `~/.local/share/lrhost`. Its licence does not allow sharing them, so keep them out of git.

## Tests

The native engine: `native/test/main.swift` runs the real plug-in on Linux, `native/test/ref.mjs` makes reference pictures with the page's code.

For the page: `lrhost/test`, usage on the first line of each file. `server.mjs`, `split.mjs` and `ljpeg.mjs` need Node only. The `.cjs` files drive WebKit through Playwright (`PLAYWRIGHT` and `WEBKIT` paths). `webkit.cjs`, `webkit-roll.cjs` and `plugin.mjs` press Apply, which uses trial conversions; `NOAPPLY=1` stops the last two before that.

`build.sh` and `build-magick.sh` rebuild the WebAssembly files with the `emscripten/emsdk` Docker image.

## Other route

`lr-check.py` compares desktop Lightroom's files with [Madeira](https://github.com/willfaust/Madeira) (Wine for iOS) and lists what is missing. Not tried on a phone.

## Licences

LibRaw, Lua, ImageMagick, Little CMS and LibTIFF are compiled into the app and `lrhost/web`, and JPEG XL (with Brotli, Highway and skcms) into the app. Their licences and sources are in `lrhost/licenses`.
