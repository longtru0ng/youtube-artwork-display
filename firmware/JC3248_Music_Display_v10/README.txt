JC3248 Music Display v10 - Signature Edition
Base: v9; JC3248W535C_I_Y 320x480 portrait, AXS15231B QSPI.

INSTALL
Extract the complete archive. Open JC3248_Music_Display_v10.ino.
Keep all three header files in the sketch folder. Use the existing v9 settings:
ESP32S3 Dev Module; ESP32 core 3.x; 16MB flash; OPI PSRAM; QIO 80MHz;
Huge APP; USB CDC On Boot disabled; GFX Library for Arduino, JPEGDEC,
NimBLE-Arduino 2.3.x. Serial Monitor: 115200 baud.
Use the existing v6 iPhone IPA. No BLE UUID or packet changes.
No SD formatting; /vinyl6 artwork cache and musicv7 preferences preserved.
Keep v9 for rollback. Test on a desk or while parked.

WHAT'S NEW
- Actual Inter rasterized SemiBold and Regular glyph sprites with Vietnamese
  precomposed accents; antialiased 4-bit masks and adaptive title sizes.
  Equal-width digit advances for elapsed and remaining time.
- Both modes: animated wavy elapsed progress, dim remaining track, rounded thumb.
  Pausing eases the amplitude to zero; Still display disables the wave.
  This is playback progress, NOT audio waveform or touch-to-seek.
- Vinyl only: slow, subtle album-colored background illumination outside
  platter. It moves during playback; no animated ambient effect in Album mode.
- Refined fixed vinyl specular highlights, metallic spindle, rounded icons.
- Coordinated 400ms artwork, base background and palette fades; title changes
  are held for the artwork grace period when fading is enabled (up to 1.2s),
  then faded toward the incoming metadata. Public release uses a nonpersonal test cover.
- Settings panel with Inter typography, rounded rows and state indicators.
- Original bottom selector, five finishes, touch playback, SD/RAM cache,
  300x300 source art, fallback artwork and settings preserved.
- No sleeve, cassette, CD or standby clock.

SETTINGS
Tap SET, then a row to adjust. Still display suppresses animation; progress
and song information can still change. Crossfade OFF disables artwork fades.
The previous vinyl9_accent.txt override still works (six hex digits).

VERIFICATION
Host C++ rendering test using a simulated canvas, ASan/UBSan: passed for
Inter glyphs, equal digit advances, all five themes, 17 tonearm positions,
progress endpoints, long Vietnamese text, both modes, deck fade endpoints,
and vinyl-only ambient mask / still-mode invariance.
Full Arduino compilation, BLE, LCD, touch, SD, and frame rate not tested here.
Two additional 320x480 RGB565 buffers use 614400 bytes of PSRAM.
The 33ms frame scheduler is a target, not a measured hardware frame rate.
INTER_LICENSE.txt contains attribution for the rasterized Inter assets.
