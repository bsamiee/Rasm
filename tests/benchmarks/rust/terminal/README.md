# [TERMINAL_BENCHMARKS]

## [01]-[WORKLOADS]

| Criterion case | Work | Oracle and instrumentation |
| --- | --- | --- |
| `console/run-csv/{ascii,unicode}/{4096,65536}` | Public `rasm_console::run` in an isolated child, streamed nested records through the real CSV sink; multilingual text, quoting and batch boundaries | Independent complete CSV byte digest; end-to-end wall time |
| `ratatui-diff/{80x24,240x80}-{sparse,full}/batch` | Ratatui's buffer diff iterator and Crossterm backend, the dependency render kernel used by Rasm's TUI session; CJK wide cells, RTL glyphs, RGB and indexed SGR, and sparse changes every 31st tile | Independently generated ANSI byte digest; shared timing, zero-allocation and process-counter workloads |
| `binding-normalization/100k-{ascii,unicode}/batch` | Rasm's public `KeyEvent::from(&Binding)` conversion, including Shift, BackTab and non-single-character uppercase mapping | Exact ordered normalized-event digest; shared timing, zero-allocation and process-counter workloads |
| `session-dispatch/100k-events` (Unix) | Public `rasm_tui::run` in a bounded child PTY, 64 bindings, 100,000 mixed ASCII, Unicode, escape-sequence and unbound events | Exact ordered action digest after terminal release; end-to-end wall time |

## [02]-[MEASUREMENT_BOUNDARIES]

The console's writers, flattening and styling functions are crate-private, and the TUI session's binding resolution and dispatch helpers are crate-private. The current keymap is a single-chord linear scan, not a key-sequence trie. No benchmark claims prefix-tree lookup or counts allocations made inside a different process. The native targets instrument only the directly callable render and normalization kernels; each allocation sample must have zero allocations and retained bytes. The subprocess cases measure the full public CLI or terminal session, including startup, I/O and teardown.
