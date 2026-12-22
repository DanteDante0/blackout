# Blackout

Tiny macOS menu bar utility that disconnects all physical monitors (real standby, zero backlight bleed) while keeping a lightweight `1920×1080` virtual main display active so background processes and remote GUI control keep working.

## Shortcuts

- **`⌃⌥⌘B`** — Create virtual main display at `(0, 0)` and disconnect all physical monitors.
- **`⌃⌥⌘C`** — Reconnect all physical monitors individually and remove the virtual display.

Both shortcuts can be remapped inline from the menu bar popover (including single keys and F-keys). Quitting Blackout automatically restores all physical monitors.

## Build & Run

Requires macOS 13+ and Xcode Command Line Tools (`xcode-select --install`).

```bash
make run
```

No Accessibility permission, DDC, or third-party dependencies required.

## Notes

Uses macOS's private `CGVirtualDisplay` and `CGSConfigureDisplayEnabled` APIs, so it works with any monitor brand out of the box (including base Apple silicon Macs capped at 2 physical displays).
