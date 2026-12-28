# Karving (SkiTelemetry — Garmin Connect IQ Data Field)

A motorsport-inspired **Complex Data Field** in Monkey C that runs alongside the native Garmin **Ski** activity on round color watches.

## Features

- **Lean Angle Gauge** — estimated carving lean angle in degrees ($\theta = \arctan(v \cdot \omega / g)$) displayed with a color-coded top arc gauge, directional arrow, and session max left/right lean angles (`L`/`R` or `SX`/`DX`).
- **Motorsport G-Meter (G-G Friction Circle)** — real-time 2D G-force target (`0.5G`, `1.0G`, `1.5G` rings), breadcrumb trail showing the last 10 curve points, peak-G marker, and color-coded live ball:
  - Horizontal axis: **Lateral G** (GPS centripetal acceleration $v \cdot \omega / g$).
  - Vertical axis: **Frontal / Longitudinal G** (low-pass filtered GPS acceleration $dv/dt / g$).
- **Turn Counter** — detects heading reversals beyond threshold while ignoring low speeds / chairlifts.
- **`.FIT` Activity Recording** — logs record-level charts (`Lean Angle`, `Lateral G`, `Frontal G`) and a session summary (`Total Turns`) via `Toybox.FitContributor`.
- **Automatic Localization** — defaults to **English** (`resources/strings/strings.xml`) and automatically switches to **Italian** (`resources-ita/strings/strings.xml`) based on the watch language.
- **Adaptive Theme & Layout** — works on dark and light backgrounds, full-screen round displays, and compact multi-field slots.

## Supported Devices

- Garmin fēnix 7 series (`fenix7`, `fenix7s`, `fenix7x`, `fenix7pro`, `fenix7pronowifi`, `fenix7spro`, `fenix7xpro`, `fenix7xpronowifi`)
- Garmin Forerunner 955 / Solar (`fr955`)
- Garmin Instinct 3 AMOLED (`instinct3amoled45mm`, `instinct3amoled50mm`)
- Minimum Connect IQ API level: `5.0.0`

## Technical Note on Accelerometer Access

Connect IQ blocks all `Toybox.Sensor` raw/polling APIs (`registerSensorDataListener`, `getInfo`, etc.) inside `datafield` apps (`Permission Required: Symbol not available to 'Data Field'`). To remain compatible with the native Ski activity, frontal G is derived from filtered GPS longitudinal acceleration (`dv/dt / g`).

## Pre-built Downloads (`.prg`)

Ready-to-sideload `.prg` binaries for `fenix7x`, `fr955`, `instinct3amoled45mm`, and `instinct3amoled50mm` are published under [**GitHub Releases**](https://github.com/dendorr/Karving/releases/latest). Copy the matching `.prg` to `GARMIN/Apps/` on your watch and add **Ski Telemetry** as a 1-field Data Screen in the native **Ski** activity.

## Build & Simulate (CLI)

From PowerShell inside `SkiTelemetry/`:

```powershell
.\build.bat fenix7x
.\build.bat fr955
.\build.bat instinct3amoled45mm
.\build.bat instinct3amoled50mm
```

In the Connect IQ Simulator, go to **Simulation → Activity Data → Simulate Data** (or load a `.fit`/`.gpx` playback file) to watch the lean arc, G-meter ball, breadcrumb trail, and turn counter animate live.

## Developer Key

A Garmin developer key (`developer_key` / `developer_key.der`) is required to compile and is intentionally excluded by `.gitignore`. Generate one with OpenSSL if needed:

```bash
openssl genrsa -out developer_key.pem 4096
openssl pkcs8 -topk8 -inform PEM -outform DER -in developer_key.pem -out developer_key.der -nocrypt
```

## License

Released under the [MIT License](LICENSE).
