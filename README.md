# Clickless

Click anything on macOS from the keyboard. Press **Esc twice** and every clickable thing gets a small label; press the key to click it. Labels sit on the key whose place on the keyboard matches the place on screen: F1 to F12 for the top of the screen, Z to / for the bottom.

- Click mode stays on until you press Esc or press nothing for 3 seconds.
- When a menu is open, only the menu gets labels. Esc closes the menu; Esc again ends click mode.
- ⌘ + key: ⌘-click (new tab). ⌃ + key: right-click. ⇧ and ⌥ work as with the mouse.
- Same key twice: double-click. Arrows scroll, ⇧ + arrows scroll a page. Space shows more labels.
- Clicking a text field ends click mode so you can type.
- Ranking uses your WhatPulse click heatmap if you have one, and learns what you click (the same thing keeps the same key).

Needs macOS 13+ and Accessibility access (System Settings → Privacy & Security → Accessibility).

```
scripts/build.sh install   # builds Clickless.app into ~/Applications
```

Swift, no dependencies, built with the Command Line Tools.

## Licence

[MIT](LICENSE)
