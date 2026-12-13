# [DOCUMENT_BENCHMARKS]

All cases use deterministic synthetic architectural documents. Criterion wall-clock targets are hook-free; the `alloc` and `counters` targets emit separate native measurements with the same case names.

| [INDEX] | [TARGET]    | [REGIMES]                                                                                |
| :-----: | :---------- | :--------------------------------------------------------------------------------------- |
|  [01]   | `pdf`       | Plain/compressed content streams and 48/192 graphics per page at 10 and 200 pages        |
|  [02]   | `typst`     | 4 and 40 pages                                                                           |
|  [03]   | `workbooks` | Independent row formulas and cross-row accumulated schedules at 10,000 and 200,000 cells |

[CASES]:
- `pdf`: content-stream text and bounding boxes, reversed-page assembly, incremental metadata edit and save, PDF/A-2b validation, revision overlay
- `typst`: cold compile, incremental compile after last-section source edit, PDF export
- `workbooks`: Calamine read, constant-memory worksheet export, dependency-ordered recalculation

[ORACLES]:
- `pdf`: exact source text digest and bounded text-span rectangles, reordered text digest, byte-prefix and reopened metadata checks
  - Compliance verdict and independent rendered color probes across the drawing grid
- `typst`: page and section/revision metadata counts, minimum shaped text and vector mark counts
  - Digest of the exported visible heading and revision, and verification of every opening schedule row
- `workbooks`: every evaluated cell checked against an independently generated arithmetic schedule digest

Typst cold case clears the global Comemo cache, and the incremental case prepares the first compilation, edits the final imported section, and resets the file store before timing. Native allocation gates omit these cache-owning compilation cases, as memoization retained across compilations is intentional and reporting it as a leak would mischaracterize the operation. Allocation measurements for PDF, prepared Typst PDF export, and workbooks include temporary setup and teardown (a disposable workbook clone among them), while Criterion and counter measurements exclude batch preparation. Expensive fixtures build only when a matching case runs.

Default `alloc` target forces moving reallocations and checks zero retained bytes. `cargo bench --locked -p rasm-bench-documents --bench alloc --features heap -- --output <path>` runs an independent DHAT measurement. Its peak heap high-water mark is not RSS, and its raw report must not overwrite the default allocation baseline.

No spatial imposition operation exists in the PDF API; assembly measures real page selection and reordering, not an invented imposition kernel. The PDF/A-2b case exercises the library's validator, not a claim of independent full standards certification.
