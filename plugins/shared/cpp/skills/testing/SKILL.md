---
name: testing
description: "Use when writing, running, or reviewing C++, Objective-C++, or Metal tests, covering Catch2 and CTest, typed outcomes, generated inputs, compile-time checks, ownership and ABI contracts, GPU readback, and sanitizers"
---

# [CPP_TESTING]

- Use `code:test` for test design, oracles, and fault injection
- Use `code:benchmark` for benchmarks

## [01]-[REGISTRATION]

Enable CTest with `include(CTest)` at the project root, define test targets under `BUILD_TESTING`, and discover cases from the linked executable:

```cmake
find_package(Catch2 CONFIG REQUIRED)
include(Catch)
add_executable(item_tests item_test.cpp)
target_link_libraries(item_tests PRIVATE item Catch2::Catch2WithMain)
catch_discover_tests(item_tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "item_tests::" EXTRA_ARGS --warn=NoAssertions ADD_TAGS_AS_LABELS)
```

- `PRE_TEST` lists cases as `ctest` starts, after signing, where the default runs the binary inside the build and macOS kills an unsigned one
- `NoAssertions` fails a case that asserted nothing, such as one with an empty range or a callback nothing called
- `EXTRA_ARGS` holds one `--option=value` item, as discovery quotes a longer list into a single argument Catch2 refuses
- Further runner options are set on `configData()` of a `Catch::Session` in a `main` of the suite, which links `Catch2::Catch2` alone
- `PROPERTIES` splits a list value into separate arguments, so an `ENVIRONMENT` of 2 variables is set by a script run after discovery
- Directory property `TEST_INCLUDE_FILES` appends that script, which calls `set_tests_properties` on the names in `<target>_TESTS`
- `TEST_PREFIX` keeps equal case names of different executables apart, as CTest names are global to a build tree
- Cases sharing a GPU, document, or other exclusive host resource take one `RESOURCE_LOCK`, as `ctest -j` runs cases of one executable at once
- `SKIP_IS_FAILURE` fails a skipped case on hosts that must hold every capability, where CTest otherwise reports it as skipped
- Executables outside Catch2 exit with their `SKIP_RETURN_CODE` on an unsupported host, a `cmake -P` driver through `cmake_language(EXIT <code>)`

## [02]-[RUNS]

| [INDEX] | [COMMAND]                                                                 | [PURPOSE]                   |
| :-----: | :------------------------------------------------------------------------ | :-------------------------- |
|  [01]   | `ctest --preset <name> --show-only=json-v1`                               | Registered cases            |
|  [02]   | `ctest --preset <name> -R '<regex>' --no-tests=error --output-on-failure` | Focused verdict             |
|  [03]   | `ctest --preset <name> -L '<tag>' --no-tests=error`                       | Cases of one tag            |
|  [04]   | `<test-executable> '<spec>' --rng-seed <seed> --warn=UnmatchedTestSpec`   | Replay of generated inputs  |
|  [05]   | `ctest --preset <name> --repeat until-fail:<count>`                       | First intermittent failure  |
|  [06]   | `<test-executable> --order rand --rng-seed <seed>`                        | In-process order dependence |

- `ctest` exits 0 when a filter matches no case, which `--no-tests=error` turns into a failure
- CTest starts one process per case, so state leaking between cases shows only when the executable runs them together
- Rows of a generator share their case's process, so a crash in one row hides every later row
- Catch2 reseeds before each case and prints its seed, so seed and case name replay every draw

Sanitizer configurations change what a green case means:
- UBSan reports and continues with exit code 0, so test builds take `-fno-sanitize-recover=all`
- ThreadSanitizer sees accesses a run performs, so its cases start workers together and repeat, in a build apart from AddressSanitizer
- LeakSanitizer is off by default on macOS, where LLVM runtimes enable it through `ASAN_OPTIONS=detect_leaks=1` and Apple's hold none
- Libraries, dependencies, and test target take one sanitizer configuration, as uninstrumented code hides its own accesses
- Use `cpp:debugging` for sanitizer reports

## [03]-[OUTCOMES]

One row type holds accepted and refused inputs alike, and one comparison checks value and error:

```cpp
template <typename Value, typename Error>
struct Catch::StringMaker<std::expected<Value, Error>> {
    static auto convert(const std::expected<Value, Error>& outcome) -> std::string {
        return outcome ? std::format("value {}", Catch::Detail::stringify(*outcome)) : std::format("refusal {}", Catch::Detail::stringify(outcome.error()));
    }
};

TEST_CASE("decimal text yields its quantity or the reason it holds none") {
    const auto [text, want] = GENERATE(table<std::string_view, std::expected<int, Parse_error>>(
        {{"17", 17}, {"", std::unexpected{Parse_error::empty}}, {"1x", std::unexpected{Parse_error::trailing}}}));
    CAPTURE(text);
    CHECK(parse_quantity(text) == want);
}
```

- `CHECK(outcome == 17)` and `CHECK(outcome == std::unexpected{reason})` compare without unwrapping, so a refusal fails the check it belongs to
- `REQUIRE(outcome.has_value())` stands before a dereference alone, as reading the inactive arm is undefined or ends the process
- Types without a `StringMaker` print as `{?}`, `std::expected` included, and `std::expected<void, Error>` takes a specialization of its own
- Enumerations print their underlying integer until a `StringMaker` constrained by `std::is_enum_v` returns `magic_enum::enum_name`
- String makers sit in one header every test file includes, as a specialization some files lack breaks the one definition rule
- `CAPTURE` lasts to the end of its scope, so a check inside a `for_each` lambda captures its element or index there

Float comparisons fail or pass on special values in ways their names hide:
- `WithinRel(0, epsilon)` matches 0 alone, as its margin scales with the operands, so `WithinAbs(want, floor) || WithinRel(want, epsilon)` covers both
- NaN fails every matcher and comparison, so a contract returning it is checked with `std::isnan`
- `WithinULP` counts in the type of its target, so a `float` result takes a `float` target
- `RangeEquals(want, close)` takes a tolerance as a predicate over each actual and expected element, and refuses ranges of unequal length

## [04]-[GENERATED_INPUTS]

`GENERATE` reruns its case from the top for each row, so device or document setup above it repeats, and 2 generators in one scope multiply:
- Generators are built on the first pass and outlive it, so rows own their data, as a view or reference to a local dangles from the second row
- `GENERATE` captures no local, `GENERATE_COPY` copies those it names, and `GENERATE_REF` serves objects outliving the whole case
- Values after the first convert explicitly to its type, so `GENERATE(1, 2.5)` yields 2, and `as<double>{}` in front names the type
- `GENERATE(lo, hi, take(n, random(lo, hi)))` runs both limits beside the draws, and `random` includes each end
- Namespaces declaring `values` or `table` call `Catch::Generators::values`, as their member hides what `GENERATE` brings in
- `TEMPLATE_LIST_TEST_CASE(name, tags, decltype(std::tuple<A, B>{}))` runs one law per type, `decltype` keeping the list one macro argument
- `TEMPLATE_TEST_CASE` and `TEMPLATE_PRODUCT_TEST_CASE` index a C array, which `-Wunsafe-buffer-usage` refuses

One function from bytes to a violation serves the fuzzer and a replay of its corpus in every other configuration:

```cpp
auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string>;

extern "C" auto LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) -> int {
    std::ranges::for_each(violation(std::views::counted(bytes, static_cast<std::ptrdiff_t>(length))), [](const std::string& found) static {
        std::println(stderr, "{}", found);
        std::abort();
    });
    return 0;
}

TEST_CASE("every corpus input keeps the model") {
    const auto path = GENERATE(from_range(files_of("corpus")));
    CAPTURE(path.string());
    CHECK(violation(bytes_of(path)) == std::nullopt);
}
```

- `violation` decodes commands through `FuzzedDataProvider`, runs them on subject and model, and names the first step where they differ
- `FuzzedDataProvider` takes integers from the end of its data and byte strings from the front, which decides how a seed is written by hand
- `std::abort` makes a violation a crash libFuzzer records, where a returned value is ignored
- New inputs go to the first corpus folder, so a scratch folder precedes the committed seeds
- `-runs=<count> -seed=<seed>` bounds a repeatable run, and `-max_total_time=<seconds>` an exploring one
- Crash files replay as a path argument, shrink under `-minimize_crash=1 -runs=<count>`, and join the seeds once fixed
- Use `cpp:build` for fuzzer instrumentation and linking

## [05]-[REFUSALS]

Compile-time refusals are checked by one concept over an accepted and a refused type:

```cpp
template <typename Store>
concept Lends = requires(Store store, Key key) { std::forward<Store>(store).find(key); };

static_assert(Lends<Table<int>&>);
static_assert(!Lends<Table<int>>);
```

- Accepted types prove the expression well formed, as a misspelled member satisfies every negated concept
- `requires` outside a template is a hard error on an invalid expression, so the refused type arrives as a template parameter
- Constant evaluation refuses undefined behavior, so `static_assert` over an algorithm checks its bounds and lifetimes for those inputs
- `if consteval` arms and intrinsics run at run time alone, so the same law also runs over values the compiler cannot fold
- Refusals inside a body (`consteval` call, `static_assert`) take `try_compile` beside an accepted source with the same headers and flags
- `try_compile` takes `NO_CACHE`, as a cached result outlives a header edit, and its `OUTPUT_VARIABLE` is matched against the expected diagnostic
- `CMAKE_TRY_COMPILE_TARGET_TYPE` of `STATIC_LIBRARY` compiles a probe that has no `main`

Fatal paths (hardening assertion, trap, `std::terminate`) run in an executable of their own, outside Catch2's signal handlers:
- CTest fails a test ended by a signal despite `WILL_FAIL`, so its command runs through `${CMAKE_COMMAND} -E env`
- `PASS_REGULAR_EXPRESSION` ignores the exit code and matches the diagnostic, so a missing library or an early exit does not pass
- Traps print nothing, so a `cmake -P` driver reads the signal's text from `RESULT_VARIABLE` of `execute_process`

## [06]-[CONCURRENCY]

Workers start together, write one element each, and join before any assertion:

```cpp
TEST_CASE("keys added at once from every thread are all held") {
    constexpr std::size_t count = 8;
    Registry registry;
    std::array<bool, count> added{};
    {
        std::latch start{count};
        std::array<std::jthread, count> workers;
        std::ranges::transform(std::views::indices(count), workers.begin(), [&](std::size_t at) {
            return std::jthread{[&, at] {
                start.arrive_and_wait();
                added[at] = registry.add(at);
            }};
        });
    }
    CHECK_THAT(added, Catch::Matchers::AllTrue());
    CHECK(registry.size() == count);
}
```

- Failed `REQUIRE`, `SKIP`, and `FAIL` throw, which ends the process on another thread, in a `noexcept` function, or across a C callback
- Assertions on other threads race unless Catch2 is built with `CATCH_CONFIG_THREAD_SAFE_ASSERTIONS`, and `GENERATE` and `SECTION` always do
- `std::vector<bool>` packs neighbors into one word, so workers writing their own elements of it race
- Work posted to the main queue runs once the case runs the main loop, and each callback the case awaits stops that loop
- Deadlines on the loop bound a hang, and a flag the last callback sets tells completion from a deadline
- Marker posted after the work proves absence, as every earlier block ran before it
- Objects a late callback reads are shared with it, as a case that ended at its deadline destroyed its locals
- Sender outcomes are recorded by a receiver, as `sync_wait` throws an error and returns an empty optional on stop

## [07]-[OWNERSHIP_AND_ABI]

Lifetime contracts are observed from outside the object, inside the case that ends them:

| [INDEX] | [CONTRACT]                             | [OBSERVATION]                                                |
| :-----: | :------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Value destroyed when its owner lets go | `std::weak_ptr` to a token it holds, expired after the call  |
|  [02]   | Lookup borrows and never copies        | `std::addressof` of found and stored equal                   |
|  [03]   | Throw while storing changes nothing    | Type throwing on its copy, then a next insert and full count |
|  [04]   | Destructor or callback reenters owner  | Token's deleter calls the owner and records its answer       |
|  [05]   | Context released once, after last call | Counters in both callbacks, read after teardown              |
|  [06]   | Output parameter on refusal            | Storage starting at a value the contract never writes        |
|  [07]   | Constness reaches elements             | `static_assert` on `std::ranges::range_reference_t`          |
|  [08]   | Exceptions stay inside a C boundary    | Row per cause (`std::bad_alloc`, `int`, `NSException`)       |

Objective-C++ ownership is read through a weak reference after the pool that could hold the object drained:

```objcpp
TEST_CASE("create hands its caller one owned reference") {
    __weak NSObject* observed = nil;
    @autoreleasepool {
        NSObject* const made __attribute__((objc_precise_lifetime)) = (__bridge_transfer NSObject*)item_create();
        REQUIRE(made != nil);
        observed = made;
    }
    const NSObject* const remaining = observed;
    CHECK(remaining == nil);
}
```

- `objc_precise_lifetime` holds `made` to the end of its scope, where ARC can release a local after its last use
- Weak reference is read into a strong local once, as each read inside an assertion retains its object again
- Extra retains leave `remaining` set, and a missing one crashes where the pool drains
- Catch2's `main` opens no autorelease pool, so a case using Objective-C opens one, or its objects live until the process exits
- Suites state `#if !__has_feature(objc_arc)` with `#error`, as without ARC a bridge transfers nothing and `__weak` observes nothing

ABI contracts are checked by a client of the installed library:
- C client compiles each public header alone, as C and as C++, as a C++ suite accepts declarations C refuses
- `static_assert` on `sizeof`, `alignof`, and `offsetof` in that client compares layout with the contract, and `-Wpadded` names hidden padding
- Install, relocation, and consumer build are CTest tests joined by `FIXTURES_SETUP` and `FIXTURES_REQUIRED`, so a failed step stops the next
- Relocated prefixes expose an install name or run path into the build tree, which resolves while that tree exists
- `ENVIRONMENT_MODIFICATION "DYLD_LIBRARY_PATH=unset:"` keeps inherited paths out, and `DYLD_PRINT_LIBRARIES=1` names the images a client loaded
- Use `cpp:interoperability` for allocation-failure harnesses
- Use `cpp:unreal` for engine automation runs

## [08]-[METAL]

GPU cases take an executable of their own, which presets for GPU hosts alone register. Each case loads the production library, specializes its function constants, and compares whole buffers, guards included:

```objcpp
TEST_CASE("doubled values fill their range and leave both guards untouched", "[gpu]") {
    const auto step = GENERATE(-1, 0, 1);
    @autoreleasepool {
        constexpr int guard = std::numeric_limits<int>::min();
        const auto gpu = checked(Gpu::open(beside_executable("kernels.metallib")));
        const auto count = checked(gpu.execution_width("doubled")) + step;
        CAPTURE(count);
        const auto source = std::views::iota(1, count + 1) | std::ranges::to<std::vector>();
        const auto output = checked(gpu.upload(std::vector(source.size() + 2UZ, guard)));
        checked(gpu.dispatch("doubled", source.size(), {{.buffer = checked(gpu.upload(source))}, {.buffer = output, .offset = sizeof(int)}}));
        const auto doubled = source | std::views::transform([](int value) static { return value + value; });
        const auto want = std::views::concat(std::views::single(guard), doubled, std::views::single(guard)) | std::ranges::to<std::vector>();
        CHECK_THAT(checked(gpu.read<int>(output)), Catch::Matchers::RangeEquals(want));
    }
}
```

`Gpu` wraps device, queue, and library in `std::expected`, and `checked` returns a held value, calls `SKIP` for an unsupported capability, and `FAIL` otherwise.

- `SKIP` names device, capability, and family, and every other refusal (library, pipeline, resource, commit) fails its case
- Outputs start at a value the kernel cannot write, NaN for floats, with known bytes after them, so an unwritten element and a write past the end fail
- Grids run below, at, and above `threadExecutionWidth` and the threadgroup extent, as a partial group breaks collectives and tile loads
- Width, height, strides, and binding offsets all differ, so a swapped axis or an ignored offset changes the result
- Cases run over one library per math mode production compiles, as relaxed math reorders sums and changes special values
- Each function constant changing a binding or formula gets a row, as specialization compiles a different kernel
- Expected values come from the definition or its inverse in `double` on the CPU, as a port of the shader's formula shares its mistakes
- Failures on images name coordinate, variant, wanted value, and read value, as printed ranges hide where they differ
- Private resources are copied to shared storage, and the copy completes, before the CPU reads them
- Waits for `MTL4CommitFeedback` are bounded and end the process at their limit, and a nil `error` precedes every read
- Each limit on a loop takes equal output at the limit and at ten times it, over a grid that finishes with no limit at all
- Feedback handlers retain the state they write and each resource of the commit, as a case ending at its deadline releases what the GPU still reads
- Dependent passes and a resource reused by the next commit run in one case, as a missing barrier leaves stale data in it
- Use `cpp:metal` for devices, GPU families, validation layers, and synchronization
