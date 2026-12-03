# S3 Music Display — JC3248 Vinyl & Album Player

A Bluetooth-only ESP32-S3 music display for iPhone, with Apple Media Service (AMS) metadata, a SwiftUI artwork companion, an animated vinyl player and a layered album display.

## Current release

- **v10.8 Multilingual Instant firmware** — release package prepared. See [one-file publishing instructions](#publish-v108) below. The public release uses a generic fallback image rather than the owner's private snowboarding photograph.
- **v10.7 Instant iPhone app** — [Swift source](iOS/ContentView.swift) · [successful unsigned IPA build](https://github.com/longtru0ng/youtube-artwork-display/actions/runs/46828338647). Compatible with v10.8; no new iPhone build is required for multilingual support.
- **v10 Signature** — [older firmware](firmware/JC3248_Music_Display_v10), retained for rollback. It requires its matching v6 app rather than the v10.7 Turbo app.
- The root `esp32_s3_music_artwork` sketch is the original prototype, not the current touchscreen firmware.

## Features

- Vinyl and Album modes, seven vinyl finishes, configurable RPM, playback-linked tonearm, automatic or fixed accent colors, wavy progress bar, synchronized crossfades, and saved display preferences.
- Responsive dedicated touch sampling; settings are on the display, not the iPhone.
- Original Inter fonts for English and Vietnamese. A microSD raster bank adds simplified and traditional Chinese, Japanese kana and kanji, Korean Hangul, CJK punctuation, and supplementary Han characters.
- Two-stage artwork delivery: a 96 × 96 preview retaining the previous background, followed by the full 300 × 300 cover and background composition.
- Turbo BLE with mandatory write-without-response data, CRC verification, separate reception/render acknowledgments, two-slot JPEG staging, packet-size auto-tuning (244/495/512 bytes), and a 30,000-byte throughput test. No legacy BLE or predictive preloading.
- Parallel iTunes US/VN lookup, optional MusicBrainz fallback, verified album reuse, manual artwork replacement, optional compact JPEG profile, and persistent `/vinyl6` artwork cache.
- Previous cover remains while searching. If no matching cover is available, the built-in fallback is selected.

## Hardware

JC3248W535C_I_Y, ESP32-S3, AXS15231B QSPI LCD, 320 × 480 portrait, microSD, 16 MB flash and 8 MB PSRAM.

| Arduino setting | Value |
| --- | --- |
| Board | ESP32S3 Dev Module |
| ESP32 Arduino core | 3.x (CI requests 3.3.0; use your proven local version if needed) |
| Flash | 16 MB |
| PSRAM | OPI PSRAM |
| Flash mode | QIO 80 MHz |
| Partition | Huge APP |
| USB CDC on boot | Disabled (CH340 UART) |
| Serial monitor | 115200 baud |

Libraries: **GFX Library for Arduino 1.6.8**, **NimBLE-Arduino 2.3.7**, **JPEGDEC**. Use a suitable USB-A to USB-C data cable.

## Publish v10.8

The owner has a prepared public-safe archive named `JC3248_v10_8_Public.zip`. The [publishing workflow](.github/workflows/publish-v108.yml) is installed. Until the archive is committed to the repository root, the latest firmware source and SD bank are not yet present on GitHub.

1. Upload the prepared ZIP, unchanged, to the root of `main` using GitHub's **Add file → Upload files**.
2. Commit the upload. The **Publish v10.8 firmware and build** workflow verifies the exact SHA-256, extracts the approved files under `firmware/`, runs the host regression tests, commits those files to main, and attempts an Arduino compile.
3. Check [Actions](https://github.com/longtru0ng/youtube-artwork-display/actions) for the result. If the automatic run is blocked by repository permissions, the archive can be extracted and its `firmware/` folder uploaded directly instead.

Archive SHA-256: `b0a43e8b160715c90a29a7b37e4cdcb32d594ea5744653d97742b25ad96bc7ec`.

After publication, the layout is:

```text
firmware/
  JC3248_Music_Display_v10_8/
    JC3248_Music_Display_v10_8.ino
    default_art.h
    glyphs.h
    vinyl_assets.h
    touch_debounce.h
    utf8_text.h
    cjk_raster.h
    INTER_LICENSE.txt
    CJK_RASTER_LICENSE.txt
    README.txt
  SD_CARD/
    cjk108.bin
  tests/
iOS/
project.yml
.github/workflows/
```

## Install v10.8

1. Keep the existing microSD card and artwork folder; do not format it.
2. Copy `firmware/SD_CARD/cjk108.bin` to the root of the card. The raster bank is approximately 16.8 MiB.
3. Open the complete v10.8 Arduino sketch folder and upload using the settings above.
4. Keep or install the v10.7 companion app from the [successful build](https://github.com/longtru0ng/youtube-artwork-display/actions/runs/46828338647). Download the `S3MusicArtwork-unsigned-IPA` artifact. The IPA is unsigned and must be signed for your own device; use the normal Apple signing process or your existing signing workflow.
5. At your desk, reboot and use **Connect New Display** if needed. Test Chinese/Japanese titles, both display modes, and artwork cache hits.

The personalized original bundle retains the owner's snowboarding photo; the public variant substitutes the same generic fallback already used by the public v10 firmware. Keep your private original locally if you prefer the personal fallback.

## Diagnostics and limitations

Use the companion app's raw BLE benchmark and packet-size auto-tune while the display is idle. The selected size is saved per peripheral and negotiated write limit. Actual BLE throughput, MTU, PHY and connection interval depend on the iPhone. Preview latency and rendering times are reported separately.

The CJK bank contains 42,841 Unicode code points and 8,941 Japanese glyph alternatives, cached on demand in PSRAM. Kana selects Japanese regional shapes; Han-only Japanese strings may use shared Chinese forms. Some rare characters and emoji may appear as question marks. English/Vietnamese remain available if the SD bank is missing.

Host-side raster loader, UTF-8, touch, Turbo BLE, and pixel-comparison tests passed for the prepared public archive. Full Arduino compilation is not yet verified. The v10.7 iOS build passed. Artwork matching may differ from YouTube Music; the app's internet access and iOS background execution affect updates. The progress wave is decorative, not an audio visualizer.

Test at a desk or while parked. Do not operate display settings while driving.

## Credits

Inter — [Inter font project](https://rsms.me/inter/), SIL Open Font License. Multilingual raster bank derived from [Noto Sans CJK](https://github.com/notofonts/noto-cjk), SIL Open Font License; attribution and license text are bundled with the sketch. Only raster data, not source font files, is included.

[Apple iTunes Search API](https://performance-partners.apple.com/search-api) · [MusicBrainz](https://musicbrainz.org/) · [XcodeGen](https://github.com/yonaskolb/XcodeGen).
