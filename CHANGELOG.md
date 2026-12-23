# Changelog

## 3.2.0 — 2026-11-14

- Settings is rebuilt: a clean window with sections down the side and every option in clear rows. Close it with Esc, ⌘W or the × key.
- Pixel icons throughout: formats, file types, steps and settings each have their own.
- Titles are smaller and calmer, and the How it works steps line up properly.
- Every window and sheet now uses the same monospaced type.

## 3.1.1 — 2026-11-14

- Cleaner look: shadows are gone, so sheets, menus and alerts sit flat on the deck.
- The format list is easier to scan, with categories on the left and what each format makes on the right.
- Better spacing and alignment on the main screen, including the How it works steps.
- Clicking the drop area twice no longer opens two file pickers.

## 3.1.0 — 2026-11-14

- The main screen now walks you through three steps: your files, the format, and where they save.
- Every file shows where its converted copy will be saved and what it will be called, before you convert.
- Formats open in one clear sheet, grouped by use, showing what each one makes. Set a size limit there too.
- Change where files are saved right from the main screen.
- When a batch is done, Show in Finder takes you straight to the new files.
- New pixel type and a cleaner light look; menu shadows are no longer cut off.

## 3.0.0 — 2026-11-14

- A complete redesign: Transcode now looks and works like a field recorder, with one window and a row of keys along the bottom.
- ADD, LOG, PRE and SET keys take you to adding files, finished files, presets and per-file settings.
- Finished files and the preset library have new screens of their own.
- Dialogs, menus and controls all match the new look, in light and dark.
- A new three-page welcome guide, which you can reopen from Help › Welcome to Transcode.

## 2.0.2 — 2026-11-08

- A small reliability fix for AI upscaling. Nothing changes in how you use Transcode.

## 2.0.1 — 2026-11-08

- A new welcome guide for first-time users, which you can reopen from Help › Welcome to Transcode.
- Redesigned Quality and Target size switch in the top bar.
- The quality menu is narrower and easier to read.
- New windows open at a smaller size, and the window can now be made narrower.

## 2.0.0 — 2026-11-07

- New look: a translucent window with one rounded container and Liquid Glass controls.
- The sidebar is now always visible, and the main controls sit in a new top bar.
- Transcode now follows your Mac's accent color.
- Cleaner, more consistent text sizes throughout the app.

## 1.1.3 — 2026-11-06

- New app icon with a Liquid Glass finish.
- New menu bar icon to match.

## 1.1.2 — 2026-11-04

- Now built for Apple silicon Macs.
- Smaller download: the updater no longer carries Intel code.

## 1.1.1 — 2026-11-02

- New About window with links to the Macloving website, support and privacy policy.
- Settings → About now shows just the version number.

## 1.1.0 — 2026-11-01

- Opens MKV, WebM, Ogg, FLV and F4V files
- Saves as MKV, FLAC or Opus, splits files into parts and makes contact sheets
- New Edit, Enhance, Watermark and Metadata sections: trim, change speed, fade, fix audio sync and more
- AI upscaling, smooth motion, denoising and voice isolation
- ⌘A selects everything and Delete removes it (undoable), plus a new Liquid Glass icon
- Updates now come from macloving.app, with an optional beta channel in Settings → Updates

## 1.0.2 — 2026-09-28

### Features
- rubber-band selection in the grid (⇧ adds, ⌘ toggles, auto-scroll), stable ⇧-click anchor
- flatter app icon — solid colour, flat glyphs, refined proportions

### Performance
- flat card fills, lazy per-card menus, memoized presets, coalesced progress, selection-independent commands, deferred inspector

### Changes
- docs: 1.0.1 release artifacts and QA report

## 1.0.1 — 2026-09-27

### Features
- new app icon — play mark inside convert arrows, gradient softened by half
- quality levels (Maximum, High, Medium, Low, Smallest) next to the Quality toggle

### Fixes
- install the cleanup trap before the version bump
- empty changelog sections no longer abort the release
- UI QA pass — 16:9 cards, toolbar never overflows, section-aware inspector, Presets crash, list alignment, US spelling, VFR detection
- target size is a ceiling — never inflate a file that already fits

### Changes
- docs: build report

## 1.0.0 — 2026-09-27

### Features
- release, appcast, DMG and string-catalog scripts; README and RELEASING docs
- SwiftUI Liquid Glass app — queue, inspector, onboarding, settings, intents, quick action
- TranscodeCore engine — probe, analysis, VT pipeline, planning, scheduler, tests

### Fixes
- DMG background colours
- commit and tag only after a successful build; pin build number during archive
- present main window at launch; wire keep-awake setting; debug snapshot tour

### Performance
- benchmark tooling, grain-aware bench fixtures

### Tests
- policy tests, network audit, UI test suite, Sparkle key, release signing config

