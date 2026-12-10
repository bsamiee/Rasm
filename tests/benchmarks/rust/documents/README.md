# [DOCUMENT_BENCHMARKS]

All cases use deterministic synthetic architectural documents. Criterion wall-clock targets are hook-free; the `alloc` and `counters` targets emit separate native measurements with the same case names.

| Target | Cases | Regimes | Oracle |
| :--- | :--- | :--- | :--- |
| `pdf` | Content-stream text and bounding boxes, reversed-page assembly, incremental metadata edit and save, PDF/A-2b validation, revision overlay | Plain/compressed content streams and 48/192 graphics per page at both 10 and 200 pages | Exact source text digest and bounded text-span rectangles, reordered text digest, byte-prefix and reopened metadata checks, compliance verdict, independent rendered color probes across the drawing grid |
| `typst` | Cold compile, incremental compile after last-section source edit, PDF export | 4 and 40 pages | Page and section/revision metadata counts, minimum shaped text and vector mark counts, digest of the exported visible heading and revision and verification of every opening schedule row |
| `workbooks` | Calamine read, constant-memory worksheet export, dependency-ordered recalculation | Independent row formulas and cross-row accumulated schedules at both 10,000 and 200,000 cells | Every evaluated cell checked against independently generated arithmetic schedule digest |

The Typst cold case clears the global Comemo cache; the incremental case prepares the first compilation, edits the final imported section, and resets the file store before timing. Native allocation gates omit these cache-owning compilation cases: retained memoization across compilations is intentional, and reporting it as a leak would mischaracterize the operation. Allocation measurements for PDF, prepared Typst PDF export, and workbooks include temporary setup and teardown (including a disposable workbook clone), while Criterion and counter measurements exclude batch preparation. Expensive fixtures are constructed only when a matching case is run.

The default `alloc` target forces moving reallocations and checks zero retained bytes. An independent DHAT run is available with `cargo bench --locked -p rasm-bench-documents --bench alloc --features heap -- --output <path>`. Its peak heap high-water mark is not RSS, and its raw report must not overwrite the default allocation baseline.

No spatial imposition operation exists in the PDF API; assembly measures real page selection and reordering, not an invented imposition kernel. The PDF/A-2b case exercises the library's validator, not a claim of independent full standards certification.
