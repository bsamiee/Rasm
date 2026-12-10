# [TERMINAL_BENCHMARKS]

## [01]-[WORKLOADS]

| Criterion case | Work | Oracle and instrumentation |
| --- | --- | --- |
| `console/run-csv/{ascii,unicode}/{4096,65536}` | Public `rasm_console::run` in an isolated child, streamed nested records through the real CSV sink; multilingual text, quoting and batch boundaries | Independent complete CSV byte digest; end-to-end wall time |
| `ratatui-cell-diff/{80x24,240x80}-{sparse,full}/batch` | Ratatui's allocation-free buffer diff iterator, the cell-diff kernel used by Rasm's TUI session; CJK wide cells, RTL glyphs, and sparse changes every 31st tile | Exact coordinate, symbol and style digest; shared timing, zero-allocation and counter workloads |
| `ratatui-diff/{80x24,240x80}-{sparse,full}/batch` | The cell diff rendered through Crossterm's ANSI backend, including RGB and indexed SGR | Independently generated ANSI byte digest; strict zero-allocation gate and native counters |
| `binding-normalization/{10k,100k}-{ascii,unicode}/batch` | Rasm's public `KeyEvent::from(&Binding)` conversion, including Shift, BackTab and non-single-character uppercase mapping | Exact ordered normalized-event digest of a preallocated output buffer; shared timing, zero-allocation and process-counter workloads |
| `session-dispatch/{10k,100k}-events` (Unix) | Public `rasm_tui::run` in a bounded child PTY, 64 bindings, 10,000 or 100,000 mixed ASCII, Unicode, escape-sequence and unbound events | Exact ordered action digest after terminal release; end-to-end wall time |

## [02]-[MEASUREMENT_BOUNDARIES]

The console's writers, flattening and styling functions are crate-private, and the TUI session's binding resolution and dispatch helpers are crate-private. The current keymap is a single-chord linear scan, not a key-sequence trie. No benchmark claims prefix-tree lookup or counts allocations made inside a different process. The native targets instrument directly callable cell diffing, ANSI encoding, and normalization; every sample must retain zero bytes and allocate zero blocks. The original zero-allocation gate also applies to ANSI encoding; any observed Crossterm formatting allocation is a failure, not an enlarged budget. All native reports verify the output digest outside the allocation or counter measurement. Timing likewise excludes reference construction and digest calculation for cell diffing, ANSI encoding, binding normalization and CSV output; cell iteration consumes every yielded cell and normalization fills a reusable event buffer. The subprocess cases measure the full public CLI or terminal session, including startup, I/O and teardown, with a bounded asynchronous PTY exchange for dispatch.
