# Bolt's Journal - Critical Performance Learnings

## 2026-11-29 - Preserve Literal Prefixes When Pre-compiling Dart RegExps
**Learning:** Combining distinct multi-word regexes with `\s+` into a single alternation like `r'\b(?:dos\s+puntos|dois\s+pontos|colon)\b'` caused a `0.93x` slowdown despite eliminating per-call `RegExp` compilation, because heterogeneous leading branches with `\s+` disable Dart VM's Boyer-Moore literal-prefix scan and evaluate the NFA at every word boundary.
**Action:** Pre-compile multi-word phrases with distinct starting literals (`dos puntos`, `dois pontos`, `colon`) as separate `static final RegExp` fields so Dart retains fast literal-prefix filtering (`1.58x` faster overall).

## 2026-12-12 - Parallelize Bible Chapter Cache Probe and Cache Sorted Verse Keys
**Learning:** In `BibleReaderTab._loadChapter()`, awaiting `offlineCache.hasChapter()` sequentially before starting `GetBibleAPI.getChapterVerses()` forces `path_provider` + filesystem `exists()` latency onto the critical path before the network request begins. Meanwhile, calling `_verses.keys.toList()..sort()` inside `_buildChapterBody()` and 7 audio/keyboard handlers re-allocates and re-sorts all verse numbers (up to 176 in Psalm 119) on every verse tap, highlight, and TTS tick, alongside per-tile `makeKey()` string interpolation.
**Action:** Start `offlineCache.hasChapter()` concurrently with the chapter fetch in `_loadChapter()`, compute `_sortedVerseNums` and `_verseHighlightKeys` once per loaded chapter, and hoist inline `RegExp` patterns in `BibleReaderTabState` to `static final` fields.

## 2026-12-14 - Omit Unconditional AnimatedOpacity & Hoist Verse Tile Objects in BibleReaderTab
**Learning:** Wrapping every `ListView.builder` verse tile in `AnimatedOpacity` mounts a stateful `AnimationController` and compositing `FadeTransition` layer on every visible tile even when Reading Ruler is disabled (`opacity: 1.0`). Inside `itemBuilder`, calling `_t(...)`, `MediaQuery.of(context)`, `readerBaseStyle.copyWith(...)`, and `BoxDecoration(...)` also reallocates invariant objects for every tile on each verse tap or TTS tick.
**Action:** Mount `AnimatedOpacity` only when `readingRulerEnabled` is true (keeping `_verseKeys[vNum]` on the outermost returned widget so `_scrollToVerse` still works), hoist invariant `TextStyle`s, `BoxDecoration`s, `BorderRadius`, and locale strings outside `itemBuilder`, and omit `BoxDecoration` on plain unhighlighted/unselected tiles.

## 2026-12-14 - Scope BibleReaderTab Verse Updates via ValueNotifier & Tile Slice Host
**Learning:** Calling `setState()` on `BibleReaderTabState` for verse taps, selection clears, focus moves, highlight toggles, and per-verse TTS playback ticks forced `_buildTopReaderBar` and all visible `ListView.builder` verse tiles to rebuild every time, even though only 1–2 verses and the bottom/audio bars changed. When scoping tile updates behind `_BibleVerseTileHost`, `readSlice()` must compute `focusV = _playingVerse ?? _focusedVerse` live instead of capturing an outer `rulerFocusVerse`, or Reading Ruler opacity goes stale.
**Action:** Drive verse selection, focus, highlight, and TTS-tick updates through `_verseUiRevision` (`ValueNotifier<int>`), `ValueListenableBuilder`s around the audio/selection bars, and per-tile `_BibleVerseTileHost` slice diffing; reserve `setState()` for chapter loads, typography edits, and audio play/pause/stop state transitions that affect the top bar.

## 2026-12-15 - Memoize Offstage `BibleReaderTab` & Lazy-Mount Creator Step Tabs
**Learning:** Even with `_creatorTabVisited` gating the Creator workspace, opening Share eagerly built all 4 Creator step tabs (`Verse`, `Background`, `Style`, `Audio & Text`) inside `IndexedStack` (including 34 `ResizeImage` background thumbnails and Style/Audio builders), and every `_MyHomePageState.setState()` in Creator mode recreated `BibleReaderTab` with 4 inline closures—forcing `didUpdateWidget` and full offstage `BibleReaderTab` rebuilds.
**Action:** Memoize `BibleReaderTab` in `_buildBibleReaderWorkspace()` keyed by its input record with method tear-offs so `Element.updateChild` short-circuits in O(1), and track `_visitedCreatorSteps` so unvisited Creator tabs render `const SizedBox.shrink()` until first opened.

## 2026-12-16 - Use `MediaQuery.disableAnimationsOf(context)` in `BibleReaderTabState.build()`
**Learning:** Calling `MediaQuery.of(context).disableAnimations` inside `BibleReaderTabState.build()` subscribes `BibleReaderTabState` to the entire `MediaQueryData` (including `viewInsets`), causing 60–120Hz keyboard show/hide animations in Creator mode to rebuild the offstage `BibleReaderTab` and bypass `_buildBibleReaderWorkspace` memoization.
**Action:** Use `MediaQuery.disableAnimationsOf(context)` instead of `MediaQuery.of(context).disableAnimations` in `BibleReaderTabState` so `BibleReaderTab` never subscribes to `viewInsets`, `size`, or `padding` changes.
