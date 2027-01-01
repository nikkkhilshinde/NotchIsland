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

You need macOS 14 or later and Apple's command line tools (`xcode-select --install`).

```bash
bash build.sh
```

This builds the app on your Mac, installs it in `~/Applications` and opens it. To quit or open it at login, use the gear icon in the island.

On a Mac without a notch, it shows as a black pill at the top of the screen.

## Permissions

macOS asks for these only when they are needed:

- **Camera:** for the mirror
- **Automation:** to control your music player, to find a cover that macOS doesn't provide, or to check your browser tabs for the one that is playing

For YouTube, a missing cover is downloaded from YouTube's image server. For Spotify, it comes from the address Spotify gives.

## Limitations

- It reads Now Playing and detects full screen through private Apple frameworks, so a macOS update could break either one.
- Browser tabs are matched by title. This works in Chrome, Safari, Brave, Edge, Vivaldi and Arc, but Firefox can only be brought to the front.
- It hides only for macOS full screen. Games that fill the screen their own way may not trigger it.

## Customise

Edit `NotchIsland.swift`, then run `build.sh` again.

- Pomodoro lengths: `minutes` in `enum Phase`
- Sizes and corner curve: `enum Layout`
