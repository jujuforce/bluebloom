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

The [offline negotiation test](../tools/codectest/aptx_adaptive_stream.m) varies the revision and rate fields in memory with aptX Adaptive explicitly selected. All eight cases allow 48 kHz. The following results cover both rate enumeration and creation of a 96 kHz configuration in Blue Bloom.

| Revision | Original rate byte `0x19` | With either or both 96 kHz flags (`0x39`, `0x99`, `0xB9`) |
| --- | --- | --- |
| R1 | 48 kHz only | 48 kHz only |
| R2 | 48 kHz only | 48 and 96 kHz |

Only the first case came from the headphones. These checks establish what Blue Bloom offers. They cannot establish what the headset would decode or how its firmware would construct an R2 reply.

## Firmware

The Bathys MG examined here reported **2.0.6** through Focal's firmware information request. macOS showed `255.15.15`, consistent with the generic Bluetooth Device ID version field `0xFFFF` in the firmware. The [public MG manifest](https://s3.eu-central-1.amazonaws.com/com.naimaudio.firmware/Headphones/index_Release-BathysMg.xml) still listed **2.0.5** when checked. Neither the macOS field nor the download index reliably identifies the installed release.

The public distribution server also supplied version 2.0.6 packages for both assistant variants. The separate software version fields in the application configuration changed from `0,2,0,5` to `0,2,0,6`. The controller patch contains a value of `0x3926` matching the observed LMP subversion in both releases. This further connects the packages to this controller family, but cannot distinguish releases or identify the exact chip.

A second read over the Bluetooth Serial Port service confirmed 2.0.6. The [GAIA application version query](https://github.com/qiu-yongheng/GAIAControl/blob/master/gaialibrary/src/main/java/com/qualcomm/libraries/gaia/GAIA.java#L530-L539) returned 16 bytes on this pair. All eight words matched the device and software fields of the full and partial update packages after accounting for byte order. The assistant variant comes from a separate query. The module ID query succeeded but returned eight zero bytes. USB provided a more specific identification.

### USB identification and recovery limits

On hardware revision 1.1, the switch position changed which USB device the Mac saw with the same cable attached. These observations came from USB descriptors, without sending vendor commands.

| Switch | USB identity | Interfaces |
| --- | --- | --- |
| DAC | `262A:1930` Focal Bathys MG | One audio control, two audio streaming and one consumer HID |
| ON | `0A12:4007` **Qualcomm QCC5126** behind hub `0A12:4010` | Consumer HID and vendor-specific HID |

The QCC5126 identification comes from the device's product string. [Other products share the numeric USB ID](https://github.com/fwupd/fwupd/blob/main/plugins/qc-s5gen2/README.md#guid-generation). Neither position advertised [standard USB firmware upgrade or mass storage](https://www.usb.org/defined-class-codes). The vendor-specific HID interface remains untested.

The [GAIA partition information queries](https://github.com/qiu-yongheng/GAIAControl/blob/master/gaialibrary/src/main/java/com/qualcomm/libraries/gaia/GAIA.java#L211-L221) both returned [unsupported](https://github.com/qiu-yongheng/GAIAControl/blob/master/gaialibrary/src/main/java/com/qualcomm/libraries/gaia/GAIA.java#L839-L842) on this pair. An archived update and a settings snapshot cannot establish a full flash backup or a working restore. The [Bathys MG manual, sections 15–17](https://dam.focal-naim.com/m/2660b521809785ee/original/Notice_Bathys_MG_web-pdf.pdf#page=23) describes app updates and a factory reset that erases saved data. It gives no same-version firmware restore procedure.

### Is 96 kHz just disabled?

**Both releases select R1. There is no confirmed Bluetooth 96 kHz switch.** The configuration schema in part 7 offers “Advertise R1” and “Advertise R2”. Reading the corresponding defaults in part 9 gives R1 with AAC, aptX and aptX Adaptive enabled alongside mandatory SBC. This matches the live endpoints. The inferred layout fits all 58 absolute configuration blocks for Amazon and 57 for Google. Each partial image carries the same part 9 as its full counterpart.

The three explicit 96 kHz choices in the schema concern wired audio. Only the S/PDIF input ceiling defaults to 96 kHz. The aptX Adaptive decoder and demultiplexer are identical across both releases and assistant variants. The schema also lists aptX HD among the optional codecs, but the packaged defaults and live endpoints omit it.

In part 9 the standalone Adaptive capability uses rate byte `0x19`, matching the live reply. A second occurrence with `0x18` is nested inside vendor `0x000A`, codec `0x0107`. Neither includes a 96 kHz flag or the R2 marker. The live latency values differ from the zeroed templates, so firmware fills in some fields at runtime.

All eight packages target `QCC512Xx`. The full images name the development board `QCC5126-AB_DEV-BRD-R2-AA`, consistent with the USB identification. The board revision does not identify the codec revision. [Qualcomm's QCC5100 brief, page 2, notes 1 and 6](https://www.qualcomm.com/content/dam/qcomm-martech/dm-assets/documents/87-CF482-1.pdf#page=2) limits its 96 kHz aptX Adaptive claim to QCC514x, QCC5151 and QCC5171. It lists QCC512x at Bluetooth 5.1, while this controller reports 5.2. The maximum decoder rate remains unconfirmed.

### Comparing receivers

FiiO's [UTWS5 v1.5 release notes](https://www.fiio.com/newsinfo/806085.html) describe a 96 kHz aptX Adaptive playback fix. Yet its firmware contains only a single matching standalone template with rate byte `0x19` and a zero extension byte. **A static template alone cannot rule out 96 kHz.** FiiO also [documents a 96 kHz aptX Adaptive test on the UTWS5 2025](https://fiio.com/utws52025_parameters).

The two UTWS5 decoders and the [FW5](https://fiio.com/fw5_parameters) decoder contain two recurring pairs of values consistent with 88,200 and 96,000 Hz in their program sections. No such pair was found in the Bathys decoder or the [BTR13](https://www.fiio.com/btr13_parameters) decoder. This comparison points to different implementations. Another implementation could use rate indices, a lookup table or ROM code. It cannot resolve the hardware or licensing question.

Treat 48 kHz as the supported Bluetooth rate for this pair. After any official update, compare a fresh capability report with the payload above and check the actual configured rate.

## Optional controls

[Blue Bloom 1.2.0](https://github.com/jonathanlu98/bluebloom/releases/tag/v1.2.0) reports hardware testing on the original Bathys. On one Bathys MG running 2.0.6, the owner confirmed that changing ANC mode, ANC intensity and logo brightness works. Two sets of readings matched for those controls, the custom EQ switch and all five EQ bands. EQ writes remain unverified on the headphones.

### Protecting Dynamic (Dynamique)

1. In **Settings › Plugins**, install or update the [Bathys profile](plugins/focal-bathys.bbplugin) and enable it for the headphones. Updating keeps the current switch setting. The lock and verifier require this fork's updated app.
2. Expand **Controls** in the menu bar. **Protect Focal EQ** starts on for headphones named Bathys MG or Focal Bathys MG. It hides and blocks the bundled plugin's EQ toggle, sliders, gain presets and reset. ANC and logo controls stay available. The lock applies to Blue Bloom's controls only. Other apps can still change the curve.
3. Choose **Check EQ** to read 23 values. The check compares EQ enabled, bank 1, −2 dB global gain and the four fields of each band below. A missing or malformed response leaves the result inconclusive. The result describes the last check. Run it again after changing settings in another app.
4. To restore the curve, select **Dynamic** in **Focal & Naim**, then check again. Blue Bloom never automatically reapplies it.

Focal describes Dynamic as close to the Harman target. These values come from the MG factory preset in Focal & Naim 8.3.2 and two matching readbacks. The original Bathys uses a different curve. The check compares raw values, including the exact Q readings.

| Band | Filter ID | Frequency | Gain | Nominal Q | Raw Q |
|---|---:|---:|---:|---:|---:|
| 1 | 10 | 80 Hz | +2.0 dB | 1 | 4096 |
| 2 | 13 | 325 Hz | −0.8 dB | 1.4 | 5732 |
| 3 | 13 | 920 Hz | +2.0 dB | 0.8 | 3276 |
| 4 | 13 | 4,500 Hz | +1.6 dB | 1.2 | 4914 |
| 5 | 11 | 11,000 Hz | +2.0 dB | 1 | 4096 |

### Manual gain edits

Turning off protection exposes manual controls for the current connection. Protection returns when the link drops or the plugin controls reload. A Blue Bloom gain preset saves the five band gains only. **Apply** writes changed gains, and a communication failure can leave a partial change. Resetting the gains to zero leaves the filter settings and global gain in place.

Profile 1.0.2 uses numbered bands because frequencies vary with the Focal preset. The sliders cover −6 to +6 dB in 0.1 dB steps since version 1.0.1. Presets saved with 1.0.0 keep their rounded gains.

Offline verification uses `bazel test //tools/codectest:headset_bathys //tools/codectest:headset_controls //tools/codectest:aptx_adaptive_stream //App:plugin_draft_test`.
