# Palette UX & Accessibility Journal

## 2026-11-28 - Target Section Scrolling & Focus Jumps in Inclusivity Scorecard
**Learning:** `ActionChip` `onFix` callbacks in `_buildInclusivityScorecard` that only call `_selectTab(...)` land users at the top of the destination tab rather than bringing the relevant control (Text Color / Contrast, Typography, or Verse input) into view.
**Action:** Route all Scorecard `onFix` actions through `_jumpToFixTarget(tabIndex, sectionKey, focusNode)` using post-frame `Scrollable.ensureVisible` (respecting `MediaQuery.disableAnimations`) and `FocusNode.requestFocus()`.
