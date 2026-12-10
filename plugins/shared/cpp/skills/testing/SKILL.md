---
name: testing
description: "Use when writing, running, or reviewing C++26, Objective-C++26, or Metal tests, covering Catch2, CTest, typed outcomes, generators, compile-time checks, ABI and ARC contracts, GPU readback, sanitizers, and benchmarks"
---

# [CPP_TESTING]

Use `code:test` for behavior selection, oracles, test design, and fault injection. Use `cpp:coding` for expression-oriented test code and `cpp:debugging` for runtime diagnosis.

| [INDEX] | [CONCERN]             | [TOOL]                                 |
| :-----: | :-------------------- | :------------------------------------- |
|  [01]   | Runner                | CTest, Catch2                          |
|  [02]   | Tables and types      | Catch2 generators and template tests   |
|  [03]   | Generated inputs      | Catch2 generators, RapidCheck          |
|  [04]   | Compile-time behavior | `static_assert`, compile-failure cases |
|  [05]   | ABI and lifetime      | C23 clients, ARC, sanitizer builds     |
|  [06]   | GPU output            | Metal 4, CPU reference, GPU validation |
|  [07]   | Benchmarks            | Google Benchmark, Metal counter heaps  |

## [01]-[REGISTRATION_AND_RUNS]

Register cases from the linked test executable rather than parsing source macros:

```cmake
find_package(Catch2 3.8 CONFIG REQUIRED)
add_executable(item_tests item_tests.cpp)
target_link_libraries(item_tests PRIVATE item Catch2::Catch2WithMain)
include(Catch)
catch_discover_tests(item_tests
    ADD_TAGS_AS_LABELS
    SKIP_IS_FAILURE
    EXTRA_ARGS --warn=NoAssertions
)
```

- Root enables CTest, and test targets take compiler, standard library, ABI, and sanitizer settings from the configuration under test
- Link `Catch2::Catch2` alone for an executable with its own `main` (host initialization or an Objective-C++ autorelease pool)
- `DISCOVERY_MODE PRE_TEST` defers discovery until CTest runs, with the executable and required runtime dependencies present
- Keep `EXTRA_ARGS` to one token (`--warn=NoAssertions`), as `CatchAddTests.cmake` quotes it into one argument; set extra flags in `Catch::Session`
- Catch2 runs the test body per generated row, but CTest registers only the test case
- Keep host-dependent tests in a separate target and label, and require every declared host capability in its dedicated run

| [INDEX] | [COMMAND]                                                                 | [READING]                   |
| :-----: | :------------------------------------------------------------------------ | :-------------------------- |
|  [01]   | `ctest --preset <name> --show-only=json-v1`                               | Registered cases            |
|  [02]   | `ctest --preset <name> -R '<regex>' --no-tests=error --output-on-failure` | Focused verdict             |
|  [03]   | `<test-executable> '<case>' --rng-seed <seed>`                            | Replay generated inputs     |
|  [04]   | `ctest --preset <name> --repeat until-fail:<count>`                       | First intermittent failure  |
|  [05]   | `<test-executable> --order rand --rng-seed <seed>`                        | In-process order dependence |

Run CTest over each supported configuration with `--no-tests=error`, and compare the discovered cases with the expected suite. Run random-order tests in one process as well, since CTest's individually discovered cases each launch a new process.

## [02]-[VALUES_AND_CASES]

Catch2 decomposes comparisons and prints operands. Required values bind after `REQUIRE` establishes their presence; absence uses an empty optional and failures compare their typed reason.

```cpp
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <string_view>

TEST_CASE("decimal text yields its quantity") {
    using Catch::Generators::table;
    const auto [text, want] = GENERATE(table<std::string_view, int>({{"3", 3}, {"17", 17}}));
    CAPTURE(text);
    const auto got = parse_quantity(text);
    REQUIRE(got.has_value());
    CHECK(*got == want);
}
```

Assume `parse_quantity` returns `std::expected<int, Parse_error>`; refusal cases use a separate table of text and `Parse_error`, then `REQUIRE_FALSE(got.has_value())` and `CHECK(got.error() == want)`.

| [INDEX] | [SUBJECT]             | [PRIMITIVE]                                   |
| :-----: | :-------------------- | :-------------------------------------------- |
|  [01]   | Comparable closed sum | `CHECK(got == Sum{Expected{value}})`          |
|  [02]   | Exact ordered range   | `CHECK_THAT(got, RangeEquals(want))`          |
|  [03]   | Unordered multiset    | `CHECK_THAT(got, UnorderedRangeEquals(want))` |
|  [04]   | Float near zero       | `WithinAbs(want, tolerance)`                  |
|  [05]   | Relative float error  | `WithinRel(want, tolerance)`                  |
|  [06]   | Representation error  | `WithinULP(want, ulps)`                       |
|  [07]   | Foreign exception     | `REQUIRE_THROWS_AS`, `CHECK_THROWS_MATCHES`   |

- Include each matcher header and use `Catch::Matchers`; combine absolute and relative tolerances when the numerical contract permits both
- Define `Catch::StringMaker<T>` for domain values lacking useful diagnostics, including typed error records
- Use `TEMPLATE_TEST_CASE` for the same law across scalar types and `TEMPLATE_PRODUCT_TEST_CASE` for template and type combinations
- Use `GENERATE` over literal rows, `GENERATE_COPY` for captured values, and `GENERATE_REF` only for references outliving generator use
- Use Catch2's `take(n, random(lo, hi))` for sampling and `REQUIRE(rc::check("unique property name", property))` for shrinking with RapidCheck
- Record the seed and failing input; RapidCheck replays through `RC_PARAMS="seed=<seed>"` or `RC_PARAMS="reproduce=<token>"`
- Keep RapidCheck property names unique and stable, as replay looks up failures by property name
- For native fuzz checks of data contracts, register a separate libFuzzer harness with `LLVMFuzzerTestOneInput` and `FuzzedDataProvider`
- Keep a corpus of representative valid inputs, bound each corpus run, and replay a failing input as a named regression case

## [03]-[COMPILE_TIME_AND_CONCURRENCY]

- Check constexpr behavior with constant inputs and `static_assert`, then exercise the same operation at run time over nonconstant inputs
- Test overload rejection with dependent `requires` expressions and consteval rejection with separate failing translation units
- Use CMake `try_compile` with `OUTPUT_VARIABLE` to check a diagnostic, beside a valid control with identical flags and headers
- Run contract violations and fatal invariants in child processes under the enforcement mode being tested, and assert their exact termination reason
- CTest `WILL_FAIL` inverts ordinary nonzero exit codes, not every crash or signal; a parent process must interpret child termination
- Assert sender completion channels and values separately; `sync_wait` maps stopped to absence and error to a thrown exception
- Drive competing operations through `std::latch`, `std::barrier`, or a scheduler under test, then join work before asserting its observable outcome
- Run address/undefined and thread sanitizer configurations separately; use `cpp:build` for instrumentation and `cpp:debugging` for reports

## [04]-[ABI_AND_HOSTS]

- Compile a C23 client of each public C ABI and link against the delivered library, checking typed status, output state, ownership, and release
- Compare `sizeof`, `alignof`, and member offsets against ABI contract values, and verify field encodings across languages
- Exercise callbacks and borrowed views at their documented lifetime limits; force teardown and assert observable release before ending the case
- Run Objective-C++ tests as `.mm` with ARC, and use an explicit `@autoreleasepool` around actions relying on autorelease lifetime
- Drain pools before checking weak references or release observations; retaining assertion locals, blocks, or fixtures changes the lifetime under test
- Use `cpp:interoperability` for allocation-failure harnesses and `cpp:unreal` for engine-owned automation runs

## [05]-[METAL_ORACLES]

Objective-C++ tests load the production MSL 4.1 library, specialize actual function constants, and dispatch through the selected Metal pipeline. Use `cpp:metal` for validation flags, encoding, and resource synchronization.

- Require device family, pipeline and resource creation, and successful completion before comparing output; absence of a GPU is no kernel verdict
- Initialize output to distinguishable sentinel values and verify all elements and untouched padding
- Test nonzero offsets and unequal strides
- Derive lane and threadgroup sizes from the pipeline, and test sizes below, at, and above each boundary, including partial groups
- Run each specialization changing a binding or formula under every production math mode
- Classify NaN and infinity separately from finite tolerances
- Keep private-resource readback copies and required barriers in the submitted work; map shared storage after completion, not after encoding
- Require timely completion of Metal 4 commit feedback and an absent `MTL4CommitFeedback.error`; report error domain and code on failure
- Compare readback to independently derived CPU values, with mismatches reporting coordinate, binding or variant, expected value, and actual value
- Test dependent passes and consecutive resource reuse to detect missing barriers and stale data

## [06]-[BENCHMARKS]

Use Google Benchmark for repeated measurements of CPU kernels and Metal workload timing. Keep functional cases separate and validate the measured operation outside its timing interval; `State::SkipWithError` reports invalid results.

- Build optimized targets and measure without sanitizers, GPU validation, or debugger attachment
- Parameterize independent sizes with `Arg`, `Args`, or `Range`, and report bytes, items, or complexity size through `benchmark::State`
- Place fixture construction outside measured iterations; include allocation and pipeline compilation only in benchmarks naming those costs
- Pass a materialized result to `benchmark::DoNotOptimize`; the compiler can still fold its computation or move invariant work out of the loop
- Use `benchmark::ClobberMemory` for observed writes to escaped storage, and vary runtime input to prevent constant evaluation
- Use separate benchmarks for queue submission, GPU execution, and end-to-end latency; never label submission time as GPU time
- Use commit feedback for workload timing or counter heaps for individual pass intervals, as in `cpp:metal`
- Feed GPU seconds to `SetIterationTime` once per iteration with `UseManualTime`
- Report repetitions, variation, and machine configuration with JSON output; compare matching inputs, compiler flags, and measured intervals
- Inspect JSON for skipped or failed samples before comparing timing results
