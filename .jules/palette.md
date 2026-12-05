# Palette UX & Accessibility Journal

## 2026-11-28 - Target Section Scrolling & Focus Jumps in Inclusivity Scorecard
**Learning:** `ActionChip` `onFix` callbacks in `_buildInclusivityScorecard` that only call `_selectTab(...)` land users at the top of the destination tab rather than bringing the relevant control (Text Color / Contrast, Typography, or Verse input) into view.
**Action:** Route all Scorecard `onFix` actions through `_jumpToFixTarget(tabIndex, sectionKey, focusNode)` using post-frame `Scrollable.ensureVisible` (respecting `MediaQuery.disableAnimations`) and `FocusNode.requestFocus()`.

## 2026-12-05 - VoiceOver Labels & Selected State on Numeric Quick-Jump Grids
**Learning:** Rendering bare numeric `FilledButton`/`OutlinedButton` cells (`Text("$numVal")`) in `_showQuickJumpSheet` causes VoiceOver to announce only `"1, button"` without distinguishing Chapter vs. Verse or exposing the active selection state. Wrapping `FilledButton` in an outer `Semantics` creates a split parent node without button/tap actions.
**Action:** Place `Semantics(selected: isCurrent, label: "$unitLabel $numVal", child: ExcludeSemantics(child: Text("$numVal")))` *inside* `FilledButton`/`OutlinedButton` so `ButtonStyleButton` merges the unit label and selected state onto a single accessible button node.
