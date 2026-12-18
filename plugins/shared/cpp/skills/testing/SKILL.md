---
name: testing
description: "Use when writing, running, or reviewing C++, Objective-C++, or Metal tests, covering Catch2, CTest, typed outcomes, generators, compile-time checks, ABI and ARC contracts, GPU readback, sanitizers, and benchmarks"
---

# [CPP_TESTING]

Use `code:test` for test design and fault injection.

## [01]-[REGISTRATION_AND_RUNS]

Enable CTest with `include(CTest)` at the project root and define test targets under `BUILD_TESTING`. Discover cases from the linked Catch2 executable.

```cmake
find_package(Catch2 CONFIG REQUIRED)
add_executable(item_tests item_tests.cpp)
target_link_libraries(item_tests PRIVATE item Catch2::Catch2WithMain)
include(Catch)
catch_discover_tests(item_tests
    ADD_TAGS_AS_LABELS
    EXTRA_ARGS --warn=NoAssertions
)
```

- Build test targets with the compiler, standard library, ABI, and sanitizer settings of the configuration under test
- Link `Catch2::Catch2` alone for an executable with its own `main` (host initialization or an Objective-C++ autorelease pool)
- Use `DISCOVERY_MODE PRE_TEST` when discovery depends on runtime setup, including signing after Xcode's post-build step
- Check CTest's generated `command` array if flags fail to parse. `CatchAddTests.cmake` can emit the entire `EXTRA_ARGS` list as one argument
- Configure runner-wide defaults through `Catch::Session` in a custom `main`
- CTest launches the executable once per discovered case. Catch2 iterates generated rows within that process
- Use `TEST_PREFIX` to distinguish matching case names from different executables
- Select host-dependent cases with `ctest -L`
- `catch_discover_tests` reports a Catch2 `SKIP` as a CTest skip, and its `SKIP_IS_FAILURE` fails one where the host must hold every capability
- Executables outside Catch2 exit with `SKIP_RETURN_CODE` on an unsupported device, which a `cmake -P` driver returns by `cmake_language(EXIT <code>)`
- Serialize cases requiring exclusive access to a host or device with CTest's `RESOURCE_LOCK`

| [INDEX] | [COMMAND]                                                                 | [PURPOSE]                   |
| :-----: | :------------------------------------------------------------------------ | :-------------------------- |
|  [01]   | `ctest --preset <name> --show-only=json-v1`                               | Registered cases            |
|  [02]   | `ctest --preset <name> -R '<regex>' --no-tests=error --output-on-failure` | Focused verdict             |
|  [03]   | `<test-executable> '<spec>' --rng-seed <seed> --warn=UnmatchedTestSpec`   | Replay generated inputs     |
|  [04]   | `ctest --preset <name> --repeat until-fail:<count>`                       | First intermittent failure  |
|  [05]   | `<test-executable> --order rand --rng-seed <seed>`                        | In-process order dependence |

Run each supported configuration with `--no-tests=error` and compare discovered cases with the expected suite. Replay with the original test selection, order, and seed.

## [02]-[VALUES_AND_CASES]

Use `REQUIRE` for conditions later assertions depend on and `CHECK` for independent comparisons. Compare an absent optional with `std::nullopt`.

```cpp
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <string_view>

#include "quantity.hpp"

TEST_CASE("decimal text yields its quantity") {
    using Catch::Generators::table;
    const auto [text, want] = GENERATE(table<std::string_view, int>({{"3", 3}, {"17", 17}}));
    CAPTURE(text);
    const auto got = parse_quantity(text);
    REQUIRE(got.has_value());
    CHECK(*got == want);
}
```

`parse_quantity` returns `std::expected<int, Parse_error>`. Test refusals in a separate table and compare with `std::unexpected{reason}` or use `REQUIRE_FALSE(got.has_value())` before reading `got.error()`.

| [INDEX] | [SUBJECT]            | [PRIMITIVE]                                   |
| :-----: | :------------------- | :-------------------------------------------- |
|  [01]   | Comparable variant   | `CHECK(got == want)`                          |
|  [02]   | Exact ordered range  | `CHECK_THAT(got, RangeEquals(want))`          |
|  [03]   | Unordered multiset   | `CHECK_THAT(got, UnorderedRangeEquals(want))` |
|  [04]   | Absolute float error | `WithinAbs(want, tolerance)`                  |
|  [05]   | Relative float error | `WithinRel(want, tolerance)`                  |
|  [06]   | ULP distance         | `WithinULP(want, ulps)`                       |
|  [07]   | Foreign exception    | `REQUIRE_THROWS_AS`, `CHECK_THROWS_MATCHES`   |

- Include each matcher header and use `Catch::Matchers`. Join `WithinAbs` and `WithinRel` with `||` when either bound is sufficient
- Match ULPs in the result's floating-point type. Check NaN and signed infinity explicitly when the numerical contract allows either
- Define `Catch::StringMaker<T>` for domain values lacking useful diagnostics, including typed error records
- Use `TEMPLATE_LIST_TEST_CASE(name, tags, decltype(std::tuple<A, B>{}))` for one law across types, needing no `using` alias for the list
- Type lists enter as one macro argument, so a bare `std::tuple<A, B>` splits at its comma, where `decltype` keeps it whole
- `TEMPLATE_TEST_CASE` and `TEMPLATE_PRODUCT_TEST_CASE` index a C array, which `-Wunsafe-buffer-usage` refuses
- Use `GENERATE` for literal rows, `GENERATE_COPY` to capture local values, and `GENERATE_REF` to capture by reference
- In a namespace declaring `values` or `table`, call `Catch::Generators::values`, as its member hides what `GENERATE`'s using-directive brings in
- Objects a generator reads while iterating must outlive that iteration, including objects reached through copied views
- Use `take(n, random(lo, hi))` for bounded Catch2 sampling and `REQUIRE(rc::check("property name", property))` for RapidCheck shrinking
- Use `RC_ASSERT` inside RapidCheck properties to report failures to the shrinker. Give each property a stable, unique name
- Record the seed and failing input. Set `RC_PARAMS="seed=<seed>"` to repeat a run or `RC_PARAMS="reproduce=<token>"` to replay a shrunk failure
- Build a separate libFuzzer target with `LLVMFuzzerTestOneInput`, using `FuzzedDataProvider` when bytes feed structured arguments
- Seed the corpus with representative accepted and rejected inputs. Bound runs with `-runs` or `-max_total_time` and replay artifacts by file path

Use `cpp:build` for fuzzer instrumentation and linking.

## [03]-[COMPILE_TIME_AND_CONCURRENCY]

- Check constexpr behavior with constant inputs and `static_assert`, then exercise the same operation at run time over nonconstant inputs
- Test overload rejection with dependent `requires` expressions and consteval rejection with separate failing translation units
- Use `try_compile` with `CMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY` for compile-only probes. Check `OUTPUT_VARIABLE` for the expected diagnostic
- Compile a valid control with the same headers and flags so a broken test environment cannot count as a successful rejection
- Run fatal paths in a child process. Check its termination status and available diagnostics from the parent
- CTest `WILL_FAIL` inverts ordinary exit codes. Check a crash's signal or platform exception status in the parent
- Record `set_value`, `set_error`, and `set_stopped` with a receiver to inspect completion channels and payloads
- `std::this_thread::sync_wait` takes a single value completion signature, throws on error, and returns an empty optional on stop
- Coordinate competing operations with `std::latch`, `std::barrier`, or a controlled scheduler
- Collect observations from workers and callbacks, then assert on the Catch2 test thread after completion
- Run ThreadSanitizer separately from AddressSanitizer. Use `cpp:debugging` for sanitizer reports

## [04]-[ABI_AND_HOSTS]

- Build and run a C client against the public header and delivered library. Check status, output state on failure, and ownership across the ABI
- Compare `sizeof`, `alignof`, and `offsetof` with ABI contract values, and verify field encodings across languages
- Exercise callbacks and borrowed views at their documented lifetime limits. Trigger teardown and assert observable release within the case
- Compile Objective-C++ tests with the ownership mode under test. Use `@autoreleasepool` where a case depends on its drain
- Observe ARC release through a weak reference after draining the pool and releasing strong references in fixtures, assertions, and callbacks
- Use `cpp:interoperability` for allocation-failure harnesses and `cpp:unreal` for engine-owned automation runs

## [05]-[METAL_ORACLES]

Load the production shader library, specialize its function constants, and dispatch through the production pipeline configuration. Use `cpp:metal` for GPU families, validation, and synchronization.

- Open the device `cpp:metal` selects, `SKIP` an unsupported error naming device, capability, and family, and `REQUIRE` success otherwise
- Require successful pipeline and resource creation and completed GPU work before comparing output
- Initialize output to distinguishable sentinel values and verify all elements and untouched padding
- Test nonzero offsets and unequal strides
- Test grid sizes below, at, and above `threadExecutionWidth` and the encoded threadgroup extent, including partial groups where supported
- Exercise each specialization that changes bindings or formulas under the math modes that use it in production
- Encode copies from private resources into CPU-visible storage and complete any readback synchronization before reading on the CPU
- Bound the wait for `MTL4CommitFeedback` and keep callback state alive across timeouts
- Require a nil `error` before readback and report its domain and code on failure
- Compare readback to independently derived CPU values, with mismatches reporting coordinate, binding or variant, expected value, and actual value
- Test dependent passes and consecutive resource reuse to detect missing barriers and stale data

## [06]-[BENCHMARKS]

Use Google Benchmark to measure CPU and GPU workloads repeatedly. Validate results outside the timed interval and report invalid samples with `State::SkipWithError`.

- Build optimized targets and measure without sanitizers, GPU validation, or debugger attachment
- Parameterize sizes with `Arg`, `Args`, or `Range`. Report work with `SetBytesProcessed`, `SetItemsProcessed`, or `SetComplexityN`
- Keep fixture construction outside measured iterations. Measure allocation and pipeline compilation in cases naming those costs
- Pass a non-const local result to `benchmark::DoNotOptimize`. Vary inputs at run time to keep pure work inside the measured iteration
- Escape a local pointer with `benchmark::DoNotOptimize` before writing through it, then call `benchmark::ClobberMemory` to preserve the writes
- Measure queue submission, GPU execution, and end-to-end latency in separate cases
- Measure completed GPU workloads with `GPUEndTime - GPUStartTime`, or use resolved pass timestamps converted to seconds
- Register GPU timing cases with `UseManualTime()` and pass elapsed GPU seconds to `SetIterationTime()` once per measured iteration
- Record repetitions and machine configuration with `--benchmark_repetitions=<count>` and `--benchmark_out=<path>`
- Compare variation across matching inputs, compiler flags, and measured intervals
- Reject comparisons with missing, skipped, or failed samples
