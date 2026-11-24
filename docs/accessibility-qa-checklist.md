# iOS & iPadOS Accessibility QA & App Store Release Checklist

Use this checklist before every TestFlight / App Store Connect release alongside the automated test suites (`flutter test` and `xcodebuild test`).

## 1. Automated Verification (CI / Local)
- [ ] Run `flutter analyze --fatal-infos` — zero warnings or infos in `lib/` and `test/`.
- [ ] Run `flutter test` — all unit, widget, iOS platform, and WCAG/HIG guideline tests pass across:
  - All 4 workflow tabs (`Verse`, `Background`, `Style`, `Audio & Text`)
  - Light, Dark, and High-Contrast themes
  - `iOSTapTargetGuideline` (≥ 44×44 pt), `androidTapTargetGuideline` (≥ 48×48 pt), and `labeledTapTargetGuideline`
  - `2.0x` Dynamic Type scaling + narrow iPhone SE (`320×568`) and compact landscape (`720×360`) viewports
  - `TargetPlatform.iOS` Apple Vision localization (`en`, `es`, `pt-BR`), HEIC validation, iOS Siri voice selection, and spoken number-word parsing
- [ ] On macOS / GitHub Actions CI, run `xcodebuild test` (`RunnerTests`) to verify native Swift WAV encoding, MP4 alignment/headers, and Apple Vision localized Alt-Text synthesis.

## 2. Xcode Accessibility Inspector
- [ ] Launch **Xcode → Open Developer Tool → Accessibility Inspector** targeting both iPhone and iPad Simulators.
- [ ] Run **Audit** on all 4 tabs (`Verse`, `Background`, `Style`, `Audio & Text`) in Light and Dark appearances.
- [ ] Audit modals: **Search Topic**, **Book Search**, **Full-Screen Preview (Vision Simulator)**, **Custom Color Picker**, **Advanced Features**, and **About & Credits**.
- [ ] Confirm **0 hit-region (<44×44 pt)**, **0 missing-description**, **0 duplicate-label**, and **0 contrast** warnings.

## 3. VoiceOver (iPhone & iPad)
- [ ] Enable **VoiceOver** (`Cmd+F5` / triple-click Side button) and swipe right/left across all 4 tabs — verify logical reading order and zero focus traps.
- [ ] Rotate the **VoiceOver Rotor** to **Headings** — confirm every major section is navigable by heading.
- [ ] Focus the **Verse Preview Card** and swipe up/down (**Rotor → Actions**) — confirm *Move text up*, *Move text down*, and *Center* reposition text with haptic feedback and zero dragging.
- [ ] Switch Bible language (`EN` ↔ `ES` ↔ `PT-BR`) while keeping UI language in English — confirm VoiceOver switches pronunciation voice automatically on the verse quote (`LocaleStringAttribute`).
- [ ] Start **Listen Preview** on mute-switched iPhone — confirm `AVAudioSession` `.playback` speaks audibly and the persistent **Stop Audio** banner remains reachable on every tab.

## 4. Voice Control
- [ ] Enable **Settings → Accessibility → Voice Control** and say *"Show names"* and *"Show numbers"*.
- [ ] Confirm unambiguous labels on every interactive element (*"Clear reference"*, *"Clear Bible verse"*, *"Dismiss status message"*, *"Reset Spacing"*, *"Reset Tracking"*).
- [ ] Dictate a Bible reference via the **Voice-to-Verse** microphone button in English (*"Psalm twenty-three verse one"*), Portuguese (*"Salmos vinte e três versículo um"*), and Spanish (*"Salmos veintitrés versículo uno"*).

## 5. Switch Control, Full Keyboard Access & iPadOS Popovers
- [ ] Enable **Settings → Accessibility → Keyboards → Full Keyboard Access** on iPad/iPhone.
- [ ] Traverse with `Tab` / `Shift+Tab` — verify visible focus rings on all controls and thumbnails.
- [ ] Use `ArrowUp`, `ArrowDown`, and `Home` on the focused Verse Preview Card to reposition text.
- [ ] Tap **Generate & Share** and **Share to Gemini** on iPad in both Portrait and Split View — confirm `UIActivityViewController` anchors cleanly without crashing.

## 6. Display & Motion Settings
- [ ] Enable **Settings → Accessibility → Display & Text Size → Larger Text** (`200%+`), **Increase Contrast**, **Differentiate Without Color**, and **Motion → Reduce Motion** — verify zero clipped text or horizontal overflow across all screens.
