# S3 Music Display — JC3248 Vinyl & Album Player

A Bluetooth-only, ESP32-S3 now-playing display for an iPhone. Apple Media Service (AMS) supplies track metadata, playback state and supported remote commands; the SwiftUI companion app searches for album artwork and transfers JPEG images over a custom BLE GATT service.

## Current versions

- **Arduino: v10 Signature Edition** — JC3248W535C_I_Y, 320 × 480 portrait, AXS15231B QSPI. The v10 release bundle is prepared separately; import its complete sketch folder into `firmware/JC3248_Music_Display_v10/` using the instructions below. The older `esp32_s3_music_artwork/` sketch is the original BLE bridge prototype, not the v10 display firmware.
- **iPhone: S3 Music Display v6** — compatible with the v10 firmware. [Source](iOS/ContentView.swift) · [Successful unsigned IPA build](https://github.com/longtru0ng/youtube-artwork-display/actions/runs/46738050945).

## V10 features

- Realistic animated vinyl with five finishes, selectable RPM, progress-linked tonearm and metallic reflections.
- Layered Album mode with a sharp foreground cover and static enlarged background. Animated ambient lighting is Vinyl-only.
- Inter antialiased glyphs, Vietnamese accents, adaptive titles, scrolling and equal-width time digits.
- Animated wavy playback progress, rounded controls, synchronized artwork fades and a shared bottom Vinyl/Album selector.
- 300 × 300 artwork, CRC-verified BLE transfers, PSRAM cache and persistent microSD artwork cache at `/vinyl6`.
- Brightness, record finish, crossfade and display-mode preferences persist across power cycles; Still display disables decorative animation.
- No cassette, CD, clock or album sleeve mode.

## Hardware and Arduino setup

| Setting | Value |
| --- | --- |
| Board | ESP32S3 Dev Module |
| ESP32 Arduino core | 3.x |
| Flash | 16 MB |
| PSRAM | OPI PSRAM (8 MB) |
| Flash mode | QIO 80 MHz |
| Partition | Huge APP |
| USB CDC on boot | Disabled (CH340 UART) |
| Serial monitor | 115200 baud |

Install **GFX Library for Arduino**, **JPEGDEC**, and **NimBLE-Arduino 2.3.x**. Use a USB-A to USB-C data cable as recommended by the display manual.

### Import the v10 firmware bundle

Extract the v10 ZIP and preserve the entire Arduino sketch folder. The target directory should contain:

```text
firmware/JC3248_Music_Display_v10/
  JC3248_Music_Display_v10.ino
  vinyl_assets.h
  default_art.h
  glyphs.h
  INTER_LICENSE.txt
  README.txt
```

All three headers are necessary. The original personalized bundle embeds a snowboarding photo in `default_art.h`; this repository is public, so use a nonpersonal fallback image when publishing unless the owner explicitly chooses to share the photo. Open the sketch and upload from Arduino IDE. Do not format the SD card. Keep the previous firmware for rollback.

## iPhone setup (Windows, no Mac required)

1. Open the [successful v6 build](https://github.com/longtru0ng/youtube-artwork-display/actions/runs/46738050945), or use the Actions tab to run the unsigned iPhone build again if the artifact expires.
2. Download the `S3MusicArtwork-unsigned-IPA` artifact and extract the IPA.
3. Install the unsigned app using Sideloadly on Windows and follow Apple's signing and Developer Mode prompts. Review the signing tool's security requirements; signing expiry depends on your account.
4. Turn off any old ESP32 music bridge, turn on the display, and open the companion app. Use **Connect New Display** if needed.
5. Play music and test artwork transfers and touch controls on a desk or while parked.

The existing XcodeGen project and hosted Intel macOS workflow are retained.

## Architecture and limitations

iPhone AMS → ESP32 playback metadata and commands. The iPhone app obtains artwork from the iTunes Search API (US/VN search), caches it and sends JPEG data via BLE. The ESP32 decodes images and caches them in PSRAM and microSD. No ESP32 Wi-Fi connection is required.

Artwork matching is not guaranteed to be identical to YouTube Music. New artwork may not download when iOS suspends the companion app. Cached artwork and supported playback commands can work without the companion app running while AMS stays connected. The waveform is a playback-progress animation, not audio amplitude or a touch-to-seek control.

V10's host-side rendering checks and ZIP integrity check passed during preparation; the new full Arduino build, frame rate, SD, touch and Bluetooth behavior still need hardware verification. The v6 iOS build succeeded. Use the static display option for in-car use; reserve animated modes and settings for parked or desktop use. Have any installation checked for safe mounting and unobstructed controls, visibility and airbags.

## Repository layout

- `iOS/` — SwiftUI/CoreBluetooth companion source
- `project.yml` — XcodeGen project specification
- `.github/workflows/build-ios.yml` — unsigned iOS build
- `esp32_s3_music_artwork/` — legacy BLE bridge prototype
- `firmware/` — destination for the current Arduino release bundle

Inter asset attribution is included in the v10 bundle as `INTER_LICENSE.txt`.

## References

- [Apple iTunes Search API](https://performance-partners.apple.com/search-api)
- [GitHub-hosted runners](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- [Inter](https://rsms.me/inter/)
