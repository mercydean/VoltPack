# VoltPack

Native iOS battery telemetry, multi-pack state-of-charge aggregation, GPS range estimation, Home/Lock Screen widgets, and Dynamic Island Live Activities for smart BLE lithium BMS packs.

## Features

- **Multi-Protocol BLE BMS Support**: Auto-detects and communicates with **JBD (Xiaoxiang)**, **Daly**, and **JK-BMS** over `FF00`, Nordic UART (`6E400001`), `FFE0`, and `FFF0` GATT services, with frame reassembly, echo filtering, and zero-delay auto-reconnect.
- **Dual / Multi-Pack Aggregation**: Combines parallel lithium battery packs into a unified capacity-weighted SOC (0.1% resolution), total remaining Wh/Ah, real-time power/current, and pack voltage spread monitoring.
- **Software Fuel Gauge & Self-Learning Range**: Trapezoidal coulomb/Wh integration anchored to BMS telemetry, paired with GPS speed-band tracking (`0-5`, `5-25`, `25-45`, `45-65`, `65+ km/h`) to automatically learn real-world Wh/km efficiency and estimate remaining range without manual input.
- **Dynamic Island & Lock Screen Live Activities**: Displays live SOC, estimated range, power draw, speed, and per-pack split while riding, with low-battery alerts and automatic teardown after leaving the vehicle.
- **Home Screen & Lock Screen Widgets (WidgetKit)**: Small and medium Home Screen widgets plus circular, rectangular, and inline Lock Screen widgets. Supports both App Group containers and a Team Keychain fallback channel so widgets continue syncing even under free Apple ID sideloading.
- **Cell-Level Diagnostics & Trace Logging**: 24S+ individual cell voltage bar charts, spread (mV), MOSFET and protection flag readouts, plus exportable structured `.log` diagnostic traces.
- **Localization**: English (base), Simplified Chinese (`zh-Hans`), and Traditional Chinese (`zh-Hant`).

---

## Building & Installing

### 1. Build via GitHub Actions (No Mac Required)

1. Push to `main` or manually run **Actions -> Build Unsigned iOS IPA -> Run workflow**.
2. Download the `VoltPack-unsigned-ipa` artifact and unzip `VoltPack-unsigned.ipa`.

### 2. Sideload to iPhone

- **SideStore / AltStore**: Import `VoltPack-unsigned.ipa` and select **Keep App Extensions** so the WidgetKit and Live Activity extensions remain enabled.
- **Sideloadly**: Drag `VoltPack-unsigned.ipa` into Sideloadly, sign with your Apple ID, and trust your certificate under **Settings -> General -> VPN & Device Management** (with **Developer Mode** enabled on iOS 16+).

### 3. Local Xcode Build

```bash
xcodegen generate
open VoltPack.xcodeproj
```
