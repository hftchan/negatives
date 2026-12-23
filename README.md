<img src="assets/icon.svg" width="64" height="64" alt="">

# Negatives

Created in [T3 Code](https://t3.codes).

Negative Lab Pro and Lightroom on an iPhone 15 Pro, without Windows.

**Download:** [Negatives.ipa](https://github.com/hftchan/negatives/releases/latest/download/Negatives.ipa) · [NegativesTest.ipa](https://github.com/hftchan/negatives/releases/latest/download/NegativesTest.ipa) (tests itself and keeps a log)

You need your own copy of Negative Lab Pro and a computer at home that serves it to your phone (see Set up). None of the plug-in is in this project or in the apps. On the first start the app asks for that computer's address. Not made by or connected to Negative Lab Pro or Adobe.

| Job | How |
|---|---|
| Edit photos | Lightroom for iOS |
| Convert film negatives with Negative Lab Pro | The Negatives app (LiveContainer), or the same page in Safari. It writes a DNG that Lightroom opens |
| Development | T3 Code over Tailscale |
| Full desktop Lightroom, if ever needed | Stream it from the laptop: `stream-host.ps1`, then Moonlight on the phone |

## How it works

Lightroom plug-ins are Lua programs. `lrhost` runs your unmodified copy of the plug-in and supplies the parts of Lightroom it calls:

- Lua, LibRaw and ImageMagick compiled to WebAssembly, spread over the processor cores
- Lightroom's plug-in functions, rewritten (`web/lrsdk.lua`, `web/host.lua`)
- a preview drawn on the GPU (`web/gpu.js`)
- a DNG writer that stores the raw data, camera profile, settings and film look (`web/dng.js`)

Lightroom does the final rendering. The preview is close to it, not identical.

## Set up

```sh
cd lrhost
sh prepare.sh "Install Negative Lab Pro v3.1.1.exe"   # your own copy, needs Docker and 1.2 GB
systemd-run --user --unit lrhost -p Restart=on-failure -p MemoryMax=1G node "$PWD/serve.mjs" ~/.local/share/lrhost/config.json
```

The service is gone after a reboot: run the last line again. The app needs it the first time, and to back up settings.

### The app

In these examples `100.1.2.3` stands for your own computer's Tailscale address. With `ask` instead of an address, as in the downloads above, the app asks for it once.

```sh
ios/build.sh http://100.1.2.3:8790   # writes ~/.local/share/lrhost/files/Negatives.ipa
```

On the phone, with Tailscale on, open `http://100.1.2.3:8790/files/Negatives.ipa`, then in LiveContainer tap + and choose the file. If picking photos does nothing, turn on Fix File Picker in LiveContainer's settings for the app.

It needs no Mac: the build uses clang and lld for Linux (kept in `~/.cache/lrhost-ios`). `ios/core.c` is a small web server inside the app, `ios/app.m` the window around it. The app contains none of the plug-in's files: it fetches your copy on the first start. Newer versions of the page are fetched the same way and used from the next start.

The app reports how it runs on the phone (times, counts, seconds away; no photos or names) to the service's log: `journalctl --user -u lrhost | grep APP`. In an `away` line, `longestPause` near 1 means iOS let it keep working. If iOS stops the page for memory, the app reopens it and goes one photo at a time until it is closed.

### The self-test app

```sh
TEST=1 ios/build.sh http://100.1.2.3:8790   # writes ~/.local/share/lrhost/files/NegativesTest.ipa
```

Installs next to the real app as "Negatives Test" and starts by itself. It runs 30 steps on the phone: loading with 1 to 6 photos at once, converting with 2 to 6 helpers, saving, restarting, working without the mini PC, heat, filling memory until iOS stops it, and working in the background. It notes each step before starting it, so after a crash it carries on with the next one. It uses its own copy of the plug-in settings and never presses Apply. Near the end it goes to the Home Screen by itself; open it again after a minute.

Each run's log, results and screenshots arrive in `~/.local/share/lrhost/reports/<run>/`; the last screen can also share the log. The steps are in `web/selftest.js`, which the app fetches like the other pages, so changing them needs no new install. `test/selftest.cjs` runs the same steps on Linux with a pretend iPhone.

### Safari

Open `http://100.1.2.3:8790`. Loading stops when you switch to another app, which the app is built to avoid.

For a home-screen app that also works offline and can share straight to Lightroom, the page needs HTTPS:

```sh
sudo tailscale serve --bg --https=8444 http://100.1.2.3:8790   # undo: sudo tailscale serve --https=8444 off
```

Then open `https://<your machine>.<your tailnet>.ts.net:8444` and choose Share > Add to Home Screen.

## Use

Add photos → Crop to the picture → Border: tap the clear film edge → Convert → adjust → Apply → Save → import in Lightroom.

Each batch you add is a roll. Tap a roll's name to work on it, or All rolls to work on everything; the plug-in only sees the photos of the chosen roll. With Whole roll on, one tap on the border sets every photo of the roll. Rolls lists them all and can convert, save, rename or delete each one, also while others are loading. In the app, rolls and edits are still there after a restart.

Roll Analysis stops with a question when exposures differ a lot. That is the plug-in's own check: use one roll per film.

Enter the licence under ⋯ > Licence and plug-in settings. It counts as one of the licence's two computers.

## Limits

- Raw files only. Apple ProRAW does not work.
- The camera needs a Negative Lab Pro profile (1,131 are included with the plug-in).
- The plug-in's files, licence and settings stay in `~/.local/share/lrhost`. Its licence does not allow sharing them, so keep them out of git.

## Tests

In `lrhost/test`, usage on the first line of each file. `server.mjs`, `split.mjs` and `ljpeg.mjs` need Node only. The `.cjs` files drive WebKit through Playwright (`PLAYWRIGHT` and `WEBKIT` paths).
`core.mjs` checks the app's server and `app.cjs` the page as the app shows it, on Linux. The iPhone part (`app.m`) is only tested by the self-test app on a phone.
`memory.cjs` runs the whole workflow and prints memory use. `webkit.cjs`, `webkit-roll.cjs` and `plugin.mjs` press Apply, which uses trial conversions; `NOAPPLY=1` stops the last two before that.

`build.sh` and `build-magick.sh` rebuild the WebAssembly files with the `emscripten/emsdk` Docker image.

## Other route

`lr-check.py` compares desktop Lightroom's files with [Madeira](https://github.com/willfaust/Madeira) (Wine for iOS) and lists what is missing. Not tried on a phone.

## Licences

LibRaw, Lua, ImageMagick, Little CMS and LibTIFF are compiled into `lrhost/web`. Their licences and sources are in `lrhost/licenses`.
