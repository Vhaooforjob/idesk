# Changelog

## Unreleased

- Shorten the menu bar's menu from 79 items to 38 (with two screens and four desktops). How things look is chosen in **Settings → Look**, the language moved to **Settings → General**, the brightness and warmth sliders are right in the menu, color mode and Night Shift are part of **Screens**, the command palette (**⌃⌥S**) and window picker (**⌃⌥M**) open with their shortcuts only, and the previous desktop, undo and show/hide the line moved into **Desktop Actions**. Every shortcut still works.
- Open the menu without waiting for the app in front to say which window is focused; an app busy with a call could hold the menu back. Submenus are filled when they open, and the sliders are made once and used again.
- Stop watching the pointer in every app while the line is set to **Only with Shortcut** and is up.
- Give back the memory of Settings a minute after it closes, and of the command palette and window picker right away. They were kept, and Settings kept updating, until iDesk quit.
- Fix iDesk freezing when another app stops answering. Looking at open windows (opening the line, the palette, the picker, window rules) waited for every app on the main thread, up to 1.5 seconds per question. It now runs in the background and gives up on an app at its first missed answer.
- Use much less CPU while the line sways: only what moves is drawn again, all cards move in the same frame, and a gentle sway runs at 15 frames a second.
- Take the line's see-through panel off the screen while the line is up, and make the name banner's panel as large as the banner instead of the whole screen, so neither is blended over a video call.
- Refresh the desktop picture and window counts after the line has come down instead of during the slide, and not at all when the pointer only passes the menu bar.
- Take the picture of a desktop 2.5 seconds after arriving instead of 0.9, and keep one that is less than a minute old, so it does not compete with apps that are still drawing.
- Open Settings and its tabs faster, and stop typing in one tab from redrawing the others. Settings uses native tabs now.
- Window rules react to title changes at most every two seconds; new windows are still handled right away.
- Look for the screens' DDC/CI channels in the background, and keep the color mode picker in place while a screen is read again.

## v1.3.2 — 2026-10-23

- Follow changes made with the screen's own buttons: while the menu or the Settings window is open, brightness, color mode and Night Shift are read again every 3 seconds, and the sliders and ticks update in place. Nothing is read while they are closed.
- Show and change the screen's own color mode (sRGB, 6500 K, 7500 K, 9300 K, User 1 and so on) in **Settings → Screens** and under **Brightness and Color → Color Mode**, for screens that list it through DDC/CI.
- Follow Night Shift as soon as it changes, from Control Center, its schedule or a shortcut.
- Report a color mode the screen refuses, and show the mode it is really in.

## v1.3.1 — 2026-10-23

- Add brightness and warmth sliders for each external screen in **Settings → Screens** and under **Brightness and Color** in the menu bar. Brightness changes the screen's own backlight over DDC/CI when the screen answers (Apple Silicon), and otherwise darkens the picture with a gamma table. Warmth always uses a gamma table, so it works on every screen. Both are remembered per screen.
- Add shortcuts: **⌃⌥↑ / ⌃⌥↓** brighten or dim the external screen under the pointer by 5%, and **⌃⌥N** turns Night Shift on or off. Change them in **Settings → General → Shortcuts**.
- Add a Night Shift switch. It is one macOS setting for all screens, and some external screens do not show it; Warmth tints a single screen.
- DDC/CI and Night Shift use private macOS APIs, so these features suit the GitHub release and not the Mac App Store. If macOS removes them, brightness falls back to software dimming and the Night Shift switch is hidden.

## v1.3.0 — 2026-10-23

- Unify desktop, window, preset and action search in the command palette, including groups, tags, favorites, pinned commands and recent history.
- Show privacy-aware app/window badges on desktop cards and accept validated picker drag-and-drop moves.
- Find minimized windows and restore them on activation; keep them excluded from move/arrangement operations until restored.
- Add proportional session layouts, preset editing/duplication, explicit ambiguous-window matching and failure-only retries that exclude already restored windows.
- Add quick window arrangements with independent geometry undo and resize verification.
- Add four App Intents/App Shortcuts, opt-in context preset triggers, and AX event-driven window rules with a slower fallback scan.
- Add an in-memory operation journal, content-free diagnostic export and GitHub release checks. Signed automatic installation awaits release configuration.
- Add per-desktop UUID-based shortcuts and configurable Undo Window Move shortcut.
- Search and focus regular windows across desktops; move multiple windows or an application's windows, with partial-success undo history.
- Add scrollable and grid Desktop Line layouts alongside fit-to-width mode.
- Export/import versioned settings with explicit desktop mapping and disabled imported rules.
- Save workspace launch items and window placements in presets; restore unique matches with per-item failure reporting.
- Route new windows by application/title using opt-in rules, with session/sleep suspension.
- Hide and purge previews per desktop, including pending captures and picker thumbnails.
- Surface settings write failures and retry from Settings.
- Keep grid retry positions and avoid cancelling in-flight window-rule verification when another AX event arrives.
- Add Vietnamese translations, regression coverage and UI render fixtures for the new workflows.

## v1.2.1 — 2026-10-21

- Restore the native macOS menu bar foreground for the iDesk icon and desktop name, fixing black text on a light-text menu bar introduced in v1.2.0.
- Keep custom desktop icons on the menu bar and custom colors inside the desktop menu, line, search and banner.
- Cut long desktop names in the menu bar to 24 characters; the tooltip and VoiceOver now give the full name.
- Keep an unreadable `settings.json` as `settings.json.bak` instead of overwriting your desktop names.
- Report a desktop switch that never arrives, with the likely cause.
- Stop re-reading desktops every two seconds while the screens sleep.
- Accept `-`, `` ` ``, arrow, Tab and Return keys in shortcuts, and reject shortcuts macOS uses to switch desktops.
- Save desktop previews in the background.

## v1.2.0 — 2026-10-20

- Add desktop search (⌃⌥S) and previous-desktop switching (⌃⌥P), tracked per display.
- Add Move without Follow and keyboard destination selection to the window picker.
- Record shortcuts directly and report invalid, duplicate or unavailable combinations.
- Personalize desktop colors and icons across the line, menu, search and banner.
- Show preview capture times, refresh current previews, clear the cache and support memory-only storage.
- Add built-in and saved workspace presets for appearance, line visibility and screen arrangements; preserve display confirmation and recovery.
- Localize new controls in English and Vietnamese.

## v1.1.2 — 2026-10-15

- Restore disabled screens before system sleep and retry on wake, including when the external-only screen was unplugged while asleep.
- Pause automatic layout changes while screens sleep and briefly after wake, preserving the external-only preference for reconnection.

## v1.1.1 — 2026-10-14

- Replace continuous pointer polling with mouse events and one-shot hover timers.
- Capture desktop previews on demand instead of every 20 seconds, coalesce repeated captures, and capture multiple displays independently.
- Pause Settings preview animation when its window is hidden or covered; pause idle animation when screens sleep or Reduce Motion is enabled.
- Lower idle animation to 15 FPS in Low Power Mode and stop unused wind and display-recovery timers.
- Keep automatic screen recovery active when iDesk has disabled a display.

## v1.1.0 — 2026-10-11

- Add a searchable window picker, opened with `⌃⌥M`, to move an application window to another desktop and follow it.
- Move windows from the menu bar and Desktop Line, with support for the window's current desktop as the source.
- Group menu options under **Desktop Actions** and **Appearance**.
- Restore the main display when an external-only setup loses its screen, and restore that external-only setup when the same display reconnects.
- Add recovery checks for partially failed display changes and verify window moves before switching desktops.
