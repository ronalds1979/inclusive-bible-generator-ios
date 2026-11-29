# Bolt's Journal - Critical Performance Learnings

## 2026-11-29 - Preserve Literal Prefixes When Pre-compiling Dart RegExps
**Learning:** Combining distinct multi-word regexes with `\s+` into a single alternation like `r'\b(?:dos\s+puntos|dois\s+pontos|colon)\b'` caused a `0.93x` slowdown despite eliminating per-call `RegExp` compilation, because heterogeneous leading branches with `\s+` disable Dart VM's Boyer-Moore literal-prefix scan and evaluate the NFA at every word boundary.
**Action:** Pre-compile multi-word phrases with distinct starting literals (`dos puntos`, `dois pontos`, `colon`) as separate `static final RegExp` fields so Dart retains fast literal-prefix filtering (`1.58x` faster overall).
