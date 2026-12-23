# Focal Bathys MG

## Playback

On the Bathys MG examined here, Blue Bloom configured aptX Adaptive R1 at **48 kHz, 24-bit stereo** in high quality mode. The adaptive bitrate ceiling was 427 kbps. A 96 kHz input will be rate-converted for this link. For native 96 kHz playback, use USB-C in DAC mode and select 96 kHz in Audio MIDI Setup. [Focal lists 24-bit 96 and 192 kHz for wired USB](https://www.focal.com/products/bathys-mg).

### Evidence from an existing Bluetooth session

The Mac recorded four matching remote version events. The [Bluetooth SIG assigned numbers](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Assigned_Numbers/out/en/index-en.html) identify manufacturer `0x000A` as Qualcomm Technologies International and LMP version `0x0B` as Bluetooth 5.2. The [LMP subversion](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Core-61/out/en/host-controller-interface/host-controller-interface-functional-specification.html#UUID-81ed98a1-98b1-dae5-a3f5-bb7bc69d39b7) `0x3926` is vendor-defined. These fields identify neither the exact chip nor the firmware version installed on the headset.

The AVDTP capability on SEID 9 had this 40-byte vendor payload, identical to the existing [R1 test vector](../tools/codectest/aptx_adaptive_stream.m).

```text
D7 00 00 00 AD 00 19 0A 37 6A 00 AF 64 4B 00 00 AA 00 00 00
00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
```

[The codec implementation](../Engine/CodecAptXAdaptive.m) reads the following fields. Offsets start at the first vendor byte above.

| Offset | Value | Meaning |
| --- | --- | --- |
| 0–5 | `D7 00 00 00 AD 00` | Qualcomm aptX Adaptive |
| 6 | `19` | 48 kHz flag set. Both 96 kHz flags (`20`, `80`) absent. |
| 15 | `00` | R1. The R2 marker would be `01`. |

The fork requires both R2 and a 96 kHz flag to offer 96 kHz. Changing bitrate or selecting aptX Adaptive explicitly cannot add a missing rate. This observation establishes the current advertised capability of one pair. It leaves the silicon's maximum rate open.

## Firmware

[Focal's Bathys MG FAQ](https://www.focal.com/products/bathys-mg) directs owners to the Focal & Naim app for updates. The app's [public MG release manifest](https://s3.eu-central-1.amazonaws.com/com.naimaudio.firmware/Headphones/index_Release-BathysMg.xml) listed **2.0.5** dated **14 February 2025** when checked. It names full and partial packages for each of the Amazon and Google voice assistants. Use the app to check what applies to a particular headset.

All four 2.0.5 packages carry the target label `QCC512Xx` in the `APPUHDR5` header. The label alone cannot establish the exact chip. [Qualcomm's QCC5100 brief, page 2](https://www.qualcomm.com/content/dam/qcomm-martech/dm-assets/documents/87-CF482-1.pdf#page=2) lists Bluetooth 5.1 for QCC512x and limits its 96 kHz aptX Adaptive claim to other variants. The observed MG controller reports Bluetooth 5.2.

Each package contains two aptX Adaptive capability templates in part 9. Both use a zero extension byte. Their rate bytes (`0x18` and `0x19`) each have the 48 kHz flag and neither 96 kHz flag. Both full packages also name the aptX Adaptive decoder and demultiplexer. The templates have zeroed latency data where the actual reply has populated fields. The live capability and the negotiated stream remain the best evidence of what the headphones support.

After any official update, compare a fresh capability report with the payload above and check the actual configured rate.

## Optional controls

[Blue Bloom 1.2.0](https://github.com/jonathanlu98/bluebloom/releases/tag/v1.2.0) reports hardware testing on the original Bathys. The [bundled profile](plugins/focal-bathys.bbplugin) also matches the name Bathys MG. **Responses on the MG remain unverified.** The offline tests use simulated replies.

1. In **Settings › Plugins**, select **Install** next to Focal Bathys. Installation leaves the new profile disabled.
2. Enabling the profile for a pair of headphones allows connection-time queries for ANC mode, strength, logo brightness, custom EQ and all five bands. Wait for the readings before changing a setting. If they fail, disable the profile.
3. Expand **Controls** in the menu bar. The five sliders cover −6 to +6 dB in 0.5 dB steps. **Save** stores the five confirmed levels under a unique name in this Mac user's preferences. **Apply** sends only the changed bands. Enable custom EQ separately to hear the curve. **Delete** removes a saved curve locally. A communication failure during Apply can leave a partial change, so check the readings afterward.

Offline verification uses `bazel test //tools/codectest:headset_bathys //tools/codectest:aptx_adaptive_stream //App:plugin_draft_test`.
