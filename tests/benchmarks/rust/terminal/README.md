# [TERMINAL_BENCHMARKS]

## [01]-[WORKLOADS]

Each Criterion case states its work and oracle:
- `console/run-csv/{ascii,unicode}/{4096,65536}`
  - Work: public `rasm_console::run` in an isolated child streams nested records through the real CSV sink
  - Inputs: multilingual text, quoting, and batch boundaries
  - Oracle: independent complete CSV byte digest, end-to-end wall time
- `ratatui-cell-diff/{80x24,240x80}-{sparse,full}/batch`
  - Work: Ratatui's allocation-free buffer diff iterator, the cell-diff kernel of Rasm's TUI session
  - Inputs: CJK wide cells, RTL glyphs, and sparse changes every 31st tile
  - Oracle: exact coordinate, symbol, and style digest, with shared timing, zero-allocation, and counter workloads
- `ratatui-diff/{80x24,240x80}-{sparse,full}/batch`
  - Work: cell diff rendered through Crossterm's ANSI backend, including RGB and indexed SGR
  - Oracle: independently generated ANSI byte digest, strict zero-allocation gate, and native counters
- `binding-normalization/{10k,100k}-{ascii,unicode}/batch`
  - Work: Rasm's public `KeyEvent::from(&Binding)` conversion, including Shift, BackTab, and non-single-character uppercase mapping
  - Oracle: exact ordered normalized-event digest of a preallocated output buffer
  - Instrumentation: shared timing, zero-allocation, and process-counter workloads
- `session-dispatch/{10k,100k}-events` (Unix)
  - Work: public `rasm_tui::run` in a bounded child PTY with 64 bindings
  - Inputs: 10,000 or 100,000 mixed ASCII, Unicode, escape-sequence, and unbound events
  - Oracle: exact ordered action digest after terminal release, end-to-end wall time

## [02]-[MEASUREMENT_BOUNDARIES]

Console writers, flattening, and styling functions are crate-private, as are the TUI session's binding resolution and dispatch helpers. Current keymap is a single-chord linear scan, not a key-sequence trie. No benchmark claims prefix-tree lookup or counts allocations made inside another process. Native targets instrument directly callable cell diffing, ANSI encoding, and normalization, and every sample must retain zero bytes and allocate zero blocks. Strict zero-allocation gate also applies to ANSI encoding, so any observed Crossterm formatting allocation is a failure, not an enlarged budget. Every native report verifies its output digest outside allocation or counter measurement. Timing likewise excludes reference construction and digest calculation for cell diffing, ANSI encoding, binding normalization, and CSV output; cell iteration consumes every yielded cell and normalization fills a reusable event buffer. Subprocess cases measure the full public CLI or terminal session, including startup, I/O, and teardown, with a bounded asynchronous PTY exchange for dispatch.
