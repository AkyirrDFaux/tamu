Update the firmware of the connected core or of a node on its bus (Bootloader service).
### How to update
- Choose the target's main binary (`.bin`, `.img`).
- Put the target in bootloader mode (hold its button while resetting/powering it on).
- Tap Update. The app checks the device against the image first: a CRC over the image's own
  length, then a read-and-compare page by page. Only the pages that differ are erased and only
  the chunks that differ are written; the CRC runs again, the changed pages are read back and
  corrected, up to five rounds. The tail past the image is neither covered nor erased.
- While the core relays an update, its display holds its frame for the whole session and returns
  to the current state when the session ends - on the jump, or after 30 s without an answered
  bootloader command.
- Reset/power-cycle the device to run the new firmware. A failed update is safe to retry.
### Sections
- **How to update** — the steps above.
- **Target** — link state, the core, a "Bootloader probe" result, a "Check for bootloader"
  button (reads offset 0; only a device in bootloader mode answers), and a switch
  "Update the connected core directly (USB)" (off = relay to a node on the bus; on = flash
  the core itself).
- **Image** — chosen file name/size and a "Choose file" button.
- **Update** — a progress bar/phase (Writing / Verifying / Correcting / Done) and the
  verified/corrections result, plus the Update button.
- **Log** — a running log of the operation.
