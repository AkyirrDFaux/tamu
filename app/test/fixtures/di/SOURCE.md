# `akyirr_tamu_v2.0A.json`

The captured setup of the akyirr rig's core (Tamu v2.0A, device address `39.1`), used by the `.DI`
tests as a **real device image**: its dynamic blocks, their keyed rows and their values are what a
`.DI` file is checked against.

- Source: `tamu-setup/akyirr/akyirr_setup.zip`, entry `1_Tamu_v2.0A.json` (a sibling repository,
  not part of `Tamu/`).
- Copied verbatim; the archive's own `created` field is `2026-11-06`.
- `sha256 158e834733cd86027afbc8c9e67c89d383c23ca61637f517d7f5c371d2eb34df`
- 131406 bytes; 3 dynamic blocks: index 0 `Subscriptions`, 1 `Left Eye`, 2 `Right Eye`.

The `.DI` file the tests feed to it is authored in `test/support/di_device.dart`
(`akyirrControlFile()`), not captured: no device held a `.DI` when the image was taken.
