# Demo music

Minstrel offers a few public-domain tracks to try it with when it finds no
media server, no paired home and no server added by address. Nothing is
bundled with the app: on request it downloads the tracks from the Internet
Archive into its cache ("On this device"), and loads the covers in this
folder from GitHub.

| Album | Tracks | Source | Licence |
|---|---|---|---|
| J. S. Bach, *Goldberg Variations* — Kimiko Ishizaka, piano | Variatio 1, Variatio 2 | [The Open Goldberg Variations](https://archive.org/details/The_Open_Goldberg_Variations-11823) | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) |
| F. Chopin, *Preludes, Op. 28* — Musopen | Nos. 1, 3, 6, 10, 23 | [Musopen – The Complete Chopin Collection](https://archive.org/details/musopen-chopin) | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) |

The covers (`goldberg.jpg`, `chopin.jpg`) were made for Minstrel and are
likewise dedicated to the public domain.

The track list lives in `lib/demo/demo_music.dart`. Its cover URLs point at
this folder on `main`, so moving or renaming these files breaks them.
