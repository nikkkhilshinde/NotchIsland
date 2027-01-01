# NotchIsland

A small Dynamic Island for the MacBook notch, written in Swift and SwiftUI. It is one source file with no dependencies.

Hover over the notch to open it. Move away and it shrinks back.

![The island open, with a song, its progress bar and a focus timer](docs/preview-open.png)

![The island closed while a song plays](docs/preview-small.png)

*Pictures from the web version, which you can [try in your browser](https://nikkkhilshinde.github.io). The Mac app looks a little different and does more.*

> Beta: it has only been run on one Mac so far.

## Features

- **Now playing:** title, cover art and controls for Spotify, Apple Music and browser video such as YouTube
- **Progress bar:** drag to jump
- **Pomodoro:** 25-minute focus sessions, automatic breaks and a daily streak. It can pause your music during breaks.
- **Mic and camera dots:** orange when an app uses the mic, green for the camera
- **Camera mirror:** a quick look at yourself before a call. Nothing is recorded.
- **Click to go back:** click the island to jump to the tab or app that is playing. While you are already looking at it, the music view stays hidden.
- **Hides in full screen:** it gets out of the way of full-screen videos and apps

## Install

**[Download NotchIsland](https://github.com/nikkkhilshinde/NotchIsland/releases/latest/download/NotchIsland.zip)** (macOS 14 or later, Apple silicon or Intel)

1. Unzip it.
2. Open `NotchIsland.app`. macOS says it can't check the app and won't open it. Click **Done**, not Move to Trash.
3. Open **System Settings > Privacy & Security** and scroll down to Security. Next to the message about NotchIsland, click **Open Anyway** and confirm.
4. The island opens by itself and says **NotchIsland is ready**. Click **Move to Applications** and it moves itself there. There is no installer and no Dock icon, as it lives in the notch.

If you missed the message, open the app again. It tells you that it is running.

To quit or open it at login, hover over the notch and use the gear icon.

### Updating

The island tells you when a new version is out. Click **Update now**, and it downloads the new version, replaces itself and reopens. You can also choose **Check for updates** from the gear icon.

It installs only a download that matches the checksum GitHub lists for it. macOS may ask for the camera and automation permissions again after an update.

Versions before 3.6 can't update themselves. Quit the old one and download the new one once. If macOS then shows error -47, an old copy is probably still running: run `pkill -x NotchIsland` in Terminal and try again.

### Why does macOS block it?

macOS opens a downloaded app without this step only if its developer has a paid Apple account ($99 a year) and Apple has scanned the app. NotchIsland is a free hobby project without that account, so macOS can't confirm who made it. The warning doesn't mean that anything harmful was found.

**Open Anyway** tells your Mac that you trust this copy. Do that only for a copy from [this repo's releases](https://github.com/nikkkhilshinde/NotchIsland/releases), which GitHub builds from the code you see here. You need to do it only once, as updates from inside the app don't ask again. To avoid it completely, build the app yourself as described below.

On a Mac without a notch, it shows as a black pill at the top of the screen.

### Build it yourself

This avoids the warning, because the app is made on your own Mac.

```bash
git clone https://github.com/nikkkhilshinde/NotchIsland.git
cd NotchIsland
bash build.sh
```

It installs the app in `~/Applications` and opens it.

You don't need Xcode for this, only Apple's free Command Line Tools (`xcode-select --install`), which include the Swift compiler. They are roughly 700 MB to download and take 1 GB or more on disk, depending on the version. The download version needs neither.

To only see what it looks like, [try the web version](https://nikkkhilshinde.github.io).

## Permissions

macOS asks for these only when they are needed:

- **Camera:** for the mirror
- **Automation:** to control your music player, to find a cover that macOS doesn't provide, or to check your browser tabs for the one that is playing

NotchIsland asks GitHub once a day whether a new version is out. It sends nothing about you or what you play.

For YouTube, a missing cover is downloaded from YouTube's image server. For Spotify, it comes from the address Spotify gives.

## Limitations

- It reads Now Playing and detects full screen through private Apple frameworks, so a macOS update could break either one.
- Browser tabs are matched by title. This works in Chrome, Safari, Brave, Edge, Vivaldi and Arc, but Firefox can only be brought to the front.
- It hides only for macOS full screen. Games that fill the screen their own way may not trigger it.

## Customise

Edit `NotchIsland.swift`, then run `build.sh` again.

- Pomodoro lengths: `minutes` in `enum Phase`
- Sizes and corner curve: `enum Layout`
