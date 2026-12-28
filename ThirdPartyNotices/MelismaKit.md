# MelismaKit Apple Music-style lyrics

Source: https://github.com/kmgcc/melismakit
Copyright: MelismaKit contributors. GNU Affero General Public License
v3.0 only (AGPL-3.0-only); the full license text ships with the
MelismaKit package (`LICENSE` in the repository above) and Coda itself
is distributed under AGPL-3.0-or-later (see `../LICENSE` / `../COPYING`).

Coda links the `MelismaKit` and `MelismaModel` Swift Package products
(from version 1.0.0) to render the now-playing lyrics column:
word-by-word highlight sweep, long-tone emphasis, background-vocal
expansion, duet alignment, translation/romanization sub-lines, ruby
annotations and interlude indicators, driven by Coda's own parsed lyric
timeline (`Sources/Coda/Features/Player/MelismaLyricsColumn.swift` maps
`ParsedLyrics` into MelismaKit's `LyricsDocument`; no MelismaKit source
is copied into this repository).

MelismaKit requires iOS 18+ / macOS 15+, so this fork raises Coda's iOS
deployment target from 16.0 to 18.0. Its lyric typesetting and motion
reference AMLL (Apple Music-like Lyrics) upstream; see the MelismaKit
repository for its own third-party notices.
