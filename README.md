# NotchIsland

A small Dynamic Island for the MacBook notch, written in Swift and SwiftUI. It is one source file with no dependencies.

Hover over the notch to open it. Move away and it shrinks back.

> Beta: it has only been run on one Mac so far.

## Features

- **Now playing:** title, cover art and controls for Spotify, Apple Music and browser video such as YouTube
- **Progress bar:** drag to jump
- **Pomodoro:** 25-minute focus sessions, automatic breaks and a daily streak. It can pause your music during breaks.
- **Volume and brightness:** a slim bar when either changes
- **Mic and camera dots:** orange when an app uses the mic, green for the camera
- **Camera mirror:** a quick look at yourself before a call. Nothing is recorded.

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
- **Automation:** to control your music player, or to find a cover that macOS doesn't provide

For YouTube, a missing cover is downloaded from YouTube's image server. For Spotify, it comes from the address Spotify gives.

## Limitations

- It reads Now Playing and screen brightness through private Apple frameworks, so a macOS update could break either one.
- Brightness works only for the built-in screen.
- Apple's own volume and brightness popup still appears.

## Customise

Edit `NotchIsland.swift`, then run `build.sh` again.

- Pomodoro lengths: `minutes` in `enum Phase`
- Sizes and corner curve: `enum Layout`
