# [ARROW]

Datasets hold 100,000, 1,000,000, or 5,000,000 energy readings with exactly 5% null zone labels. Easy inputs have sorted sensor UUIDs and 32 zones; hard inputs transpose UUID order across row groups and have one zone per pair of sensors. Parquet projection scan and 256-key lookup read an in-memory Parquet fixture written through `rasm-arrow`, and the IPC workload groups dictionary-encoded zone strings after typed decoding. Ordered Xxh3 digests check each result against generated records or independently derived group totals.

Target `arrow` measures wall time without allocator instrumentation, and `paired` interleaves the selective lookup matrix. Target `alloc` uses forced-moving reallocation accounting and checks zero retained bytes, and `counters` reports Darwin process instructions, cycles, and footprint. `nx bench rasm_bench_data -c heap` measures DHAT peak bytes (heap high-water marks, not RSS) against its own baseline, and `-c update-heap` records that baseline.
