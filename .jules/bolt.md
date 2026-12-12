# Bolt's Journal - Critical Performance Learnings

## 2026-11-29 - Preserve Literal Prefixes When Pre-compiling Dart RegExps
**Learning:** Combining distinct multi-word regexes with `\s+` into a single alternation like `r'\b(?:dos\s+puntos|dois\s+pontos|colon)\b'` caused a `0.93x` slowdown despite eliminating per-call `RegExp` compilation, because heterogeneous leading branches with `\s+` disable Dart VM's Boyer-Moore literal-prefix scan and evaluate the NFA at every word boundary.
**Action:** Pre-compile multi-word phrases with distinct starting literals (`dos puntos`, `dois pontos`, `colon`) as separate `static final RegExp` fields so Dart retains fast literal-prefix filtering (`1.58x` faster overall).

## 2026-12-12 - Parallelize Bible Chapter Cache Probe and Cache Sorted Verse Keys
**Learning:** In `BibleReaderTab._loadChapter()`, awaiting `offlineCache.hasChapter()` sequentially before starting `GetBibleAPI.getChapterVerses()` forces `path_provider` + filesystem `exists()` latency onto the critical path before the network request begins. Meanwhile, calling `_verses.keys.toList()..sort()` inside `_buildChapterBody()` and 7 audio/keyboard handlers re-allocates and re-sorts all verse numbers (up to 176 in Psalm 119) on every verse tap, highlight, and TTS tick, alongside per-tile `makeKey()` string interpolation.
**Action:** Start `offlineCache.hasChapter()` concurrently with the chapter fetch in `_loadChapter()`, compute `_sortedVerseNums` and `_verseHighlightKeys` once per loaded chapter, and hoist inline `RegExp` patterns in `BibleReaderTabState` to `static final` fields.
