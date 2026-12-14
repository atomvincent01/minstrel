# Minstrel

**Your own music library on your phone, on your hi-fi and in the car.**

Minstrel is an open-source music player for Android and iOS that plays the library you already have: the music on your NAS or computer, served by MinimServer, Gerbera, Jellyfin, Plex or any other UPnP/DLNA server, or by Navidrome and other Subsonic servers. No cloud service, no account, no subscription, no tracking.

[App Store](https://apps.apple.com/app/id6824308327) · [Google Play](https://play.google.com/store/apps/details?id=org.minstrelplayer.minstrel) · [minstrelplayer.org](https://minstrelplayer.org)

<p>
  <img src="docs/shots/phone-home.jpg" width="200" alt="Main screen with a home, music servers and a network player">
  <img src="docs/shots/phone-composers.jpg" width="200" alt="Browsing by composer">
  <img src="docs/shots/phone-playing.jpg" width="200" alt="Now Playing, sending to a network player">
</p>
<p>
  <img src="docs/shots/aa-playing.jpg" width="610" alt="Android Auto, playing from the home library">
</p>

## What it does

- **Browse your server's own menus**: folders, albums, artists, and whatever else it indexes: composer, work, conductor. Gapless playback, lossless files as they are.
- **Play on your hi-fi**: send the queue to UPnP/DLNA and OpenHome streamers and amplifiers, and take it back to the phone when you leave.
- **In the car**: Android Auto and CarPlay, with recent albums, search and voice.
- **Away from home**: [minstrel-launchpad](https://github.com/imush/minstrel-launchpad), a small service at home, lets the phone reach your library over mobile data, with optional compression. Three ways in: over IPv6 with no port forwarding (one firewall rule; the launchpad finds its own addresses), by forwarding one IPv4 port, or through a [satellite](https://github.com/imush/minstrel-satellite) relay that needs nothing opened at home, even behind carrier-grade NAT.
- **Offline**: tracks you play can be kept on the phone, with their covers, for places with no signal.
- **Navidrome and Subsonic**: through the launchpad's Subsonic bridge, including playback on network players and a Composers list.
- **Made with classical listeners in mind**: long titles, browsing by composer, a choosable second line in lists.

Guides: [using the app](https://minstrelplayer.org/app) · [in the car](https://minstrelplayer.org/car) · [classical music](https://minstrelplayer.org/classical) · [Navidrome](https://minstrelplayer.org/navidrome) · [launchpad setup](https://minstrelplayer.org/launchpad)

## The pieces

| Repository | What | Language |
|---|---|---|
| [imush/minstrel](https://github.com/imush/minstrel) | The app, for Android and iOS | Flutter / Dart |
| [imush/minstrel-launchpad](https://github.com/imush/minstrel-launchpad) | Home service: remote access, Subsonic bridge, compression | Go |
| [imush/minstrel-satellite](https://github.com/imush/minstrel-satellite) | Relay for homes that can't open a port; passes encrypted traffic it can't read | Go |

## Building

Install [Flutter](https://docs.flutter.dev/get-started/install), then:

```sh
flutter pub get
flutter run            # on a connected device or simulator
flutter test           # app tests
(cd packages/minstrel_core && dart test)
```

## Help and contributing

Questions and ideas: [Discussions](https://github.com/imush/minstrel/discussions). Bugs: [Issues](https://github.com/imush/minstrel/issues). Pull requests are welcome; for anything large, open a discussion first.

## License

BSD 3-Clause; see [LICENSE](LICENSE).
