# just_audio 0.10.6 for Minstrel

This is the runtime subset of [just_audio 0.10.6](https://pub.dev/packages/just_audio/versions/0.10.6)
under the included MIT license, like the audio_service override in this repository.
The pub archive SHA-256 is e60aa97b233ddea025e13dfac59195207f528fa5e9e4a4a49a8c0766701e5fe6.

Minstrel needs native byte-range reads from growing, sometimes sparse files.
StreamAudioSource would serve them over a loopback HTTP server. The private
`minstrel-cache` scheme instead connects Media3's CacheDataSource and
AVFoundation's MinstrelCacheLoader to CacheAudioChannel in the app. A request
uses only a queue source ID and a fresh reader ID. Dart resolves the ranges
against the cache, preserving download ownership, validation and cancellation.
Files already complete at queue load use native file URLs.

When updating, compare the AudioPlayer and UriAudioSource wiring in both
platform directories, the two new readers and the header proxy guard in
lib/just_audio.dart. Other upstream changes are whitespace cleanup only.
