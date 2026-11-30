# [EFFECTS]

Covers side effects at a boundary, from a pure core to the sender a host starts once.

## [01]-[ISOLATION]

Functions are pure when their result depends on their arguments alone and they change nothing a caller observes. Hidden inputs make a function impure, and writes to them, files, logs, documents, and GPU commands are its hidden outputs:

| [INDEX] | [SOURCE]         | [MEMBERS]                                                                |
| :-----: | :--------------- | :----------------------------------------------------------------------- |
|  [01]   | Mutable statics  | `static` locals holding state, namespace-scope variables, `thread_local` |
|  [02]   | Process state    | `std::getenv`, current directory, global locale, `errno`                 |
|  [03]   | Time and entropy | `std::chrono::steady_clock::now()`, `std::random_device`                 |
|  [04]   | Host singletons  | `RhinoApp().ActiveDoc()`, `MTLCreateSystemDefaultDevice()`               |

Functions reading a hidden input take its value as a parameter, and functions writing a hidden output split into a pure computation returning what to write and a boundary performing the write:

```cpp rhino
#include <span>
#include <vector>

struct Segment {
    ON_3dPoint from;
    ON_3dPoint to;
};

[[nodiscard]] auto handles(const ON_Line& baseline, const ON_3dVector& up, double rise) -> std::vector<Segment> {
    const ON_3dPoint midpoint = baseline.Midpoint();
    return {{.from = baseline.from, .to = baseline.to}, {.from = midpoint, .to = midpoint + (rise * up)}};
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const Segment> segments) -> void {
    for (const Segment& segment : segments) {
        pipeline.DrawLine(segment.from, segment.to);
    }
}
```

`handles` reads its arguments alone, so it runs ahead of a frame, for another viewport, or in a test, and `draw` holds the frame's one effect, a `DrawLine` per segment, with no computation left in its callback.

- Calculation and mutation of one object split: the calculation returns a change, and its caller applies it
- Output parameters filling a caller's container become a returned aggregate, a C face's out parameter aside as the call's result slot
- Host callbacks call one boundary function performing their effects, and every function it calls returns values

## [02]-[INJECTION]

Dependencies arrive in the narrowest form a consumer reads:

| [INDEX] | [DEPENDENCY]                                     | [FORM]                                                  |
| :-----: | :----------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Snapshot (instant, tolerance, settings)          | Value parameter the host reads once per call            |
|  [02]   | Clock measuring elapsed time inside a component  | Template parameter checked by `std::chrono::is_clock_v` |
|  [03]   | Host resource (device, command buffer, document) | Parameter from the caller                               |
|  [04]   | Context every step of a sender reads             | Environment query                                       |

```cpp
#include <chrono>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

struct Tile {
    std::uint32_t index;
    std::chrono::steady_clock::time_point rendered;
};

[[nodiscard]] auto expired_tiles(std::span<const Tile> tiles, std::chrono::steady_clock::time_point now, std::chrono::steady_clock::duration lifetime) -> std::vector<std::uint32_t> {
    return tiles | std::views::filter([now, lifetime](const Tile& tile) { return now - tile.rendered > lifetime; }) | std::views::transform(&Tile::index) | std::ranges::to<std::vector>();
}
```

`expired_tiles` reads one instant for every tile, so each decision of a frame sees the same time and a replay passes recorded instants, where a `now()` per tile drifts across one frame. Frame callbacks read `std::chrono::steady_clock::now()` once and pass it.

- Composition roots alone name `std::chrono::steady_clock` and `std::getenv`, and pass the values they read
- Metal resources belong to the device that made them, so packages take their caller's device, never `MTLCreateSystemDefaultDevice()`
- `rhinoSdkApp.h` marks `ActiveDoc()` for removal, so code reads the document its command, object, or caller names
- Modeless panels read `CRhinoDoc::ModelessUserInterfaceDocSerialNumber()`, the document Rhino assigns them

## [03]-[DEFERRAL]

Senders describe work and run nothing until a consumer connects and starts them, where `std::async` and `std::jthread` start at their call. `stdexec` implements `std::execution`, which libc++ lacks:

| [INDEX] | [STEP]                          | [MEMBER]                      |
| :-----: | :------------------------------ | :---------------------------- |
|  [01]   | Value to value                  | `then`                        |
|  [02]   | Value to sender                 | `let_value`                   |
|  [03]   | Error to value or sender        | `upon_error`, `let_error`     |
|  [04]   | Stopped to value or sender      | `upon_stopped`, `let_stopped` |
|  [05]   | Start on or move to a scheduler | `starts_on`, `continues_on`   |
|  [06]   | Independent senders together    | `when_all`                    |
|  [07]   | Completion at the host          | `sync_wait`                   |

```cpp
#include <exec/static_thread_pool.hpp>
#include <exec/variant_sender.hpp>
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <span>
#include <tuple>
#include <utility>

enum class Refusal : std::uint8_t {
    Empty,
    Degenerate,
};

struct Range {
    float minimum;
    float maximum;
};

[[nodiscard]] auto range_of(std::span<const float> plane) noexcept -> std::expected<Range, Refusal> {
    if (plane.empty()) {
        return std::unexpected{Refusal::Empty};
    }
    const auto [minimum, maximum] = std::ranges::minmax(plane);
    return minimum < maximum ? std::expected<Range, Refusal>{Range{.minimum = minimum, .maximum = maximum}} : std::unexpected{Refusal::Degenerate};
}

auto normalize(std::span<float> plane, Range range) noexcept -> void {
    std::ranges::transform(plane, plane.begin(), [range](float sample) { return (sample - range.minimum) / (range.maximum - range.minimum); });
}

template <typename Value, typename Error>
[[nodiscard]] auto lift(std::expected<Value, Error> result) noexcept {
    using Lifted = exec::variant_sender<decltype(stdexec::just(std::declval<Value>())), decltype(stdexec::just_error(std::declval<Error>()))>;
    return result ? Lifted{stdexec::just(*std::move(result))} : Lifted{stdexec::just_error(std::move(result).error())};
}

template <stdexec::scheduler Scheduler>
[[nodiscard]] auto normalization(Scheduler scheduler, std::span<float> plane) {
    return stdexec::starts_on(scheduler, stdexec::just(std::span<const float>{plane}) | stdexec::then(range_of)) | stdexec::let_value(lift<Range, Refusal>)
           | stdexec::then([plane](Range range) noexcept { normalize(plane, range); });
}

auto main() -> int {
    exec::static_thread_pool pool{2};
    std::array samples{0.2F, 0.6F, 1.4F};
    const auto outcome = stdexec::sync_wait(normalization(pool.get_scheduler(), std::span<float>{samples}) | stdexec::then([]() noexcept { return std::expected<void, Refusal>{}; })
                                            | stdexec::upon_error([](Refusal refusal) noexcept { return std::expected<void, Refusal>{std::unexpect, refusal}; }));
    return outcome && std::get<0>(*outcome) ? EXIT_SUCCESS : EXIT_FAILURE;
}
```

`normalization` builds a description, and nothing runs until `sync_wait` connects it, starts it, and blocks the calling thread until it completes. `range_of` refuses an empty or flat plane, and `lift` moves that refusal onto the error channel through an `exec::variant_sender` of `just` and `just_error`, as stdexec ships no adaptor from `std::expected`. `normalize` runs on the pool thread `range_of` completed on.

- Callables passed to sender adaptors are `noexcept`, as a callable that can throw adds `set_error_t(std::exception_ptr)` to every later sender, which each error handler then accepts
- Refusals a caller branches on stay `std::expected` values, and `lift` enters the error channel where a later step reads the value alone
- `sync_wait` throws an error completion's value, terminating where exceptions are off, so a host folds the error channel into a `std::expected` before it
- Disengaged `std::optional` results of `sync_wait` are the stopped completion
- `sync_wait` blocks its thread, so it runs at a composition root alone, never on a pool thread or a host's main thread
- `when_all` requires one value completion per child, and `sync_wait` requires one in total

## [04]-[ENVIRONMENT]

Receivers carry an environment answering queries, and a sender reads it once started, so work is described before its context exists and runs in the context a host supplies:

| [INDEX] | [QUERY]          | [ANSWERS]                                     |
| :-----: | :--------------- | :-------------------------------------------- |
|  [01]   | `get_stop_token` | Token a stop request reaches                  |
|  [02]   | `get_scheduler`  | Scheduler later work runs on                  |
|  [03]   | `get_allocator`  | Allocator for operation state `spawn` creates |

```cpp
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <print>
#include <span>
#include <tuple>

struct GetTolerance {
    template <typename Env>
        requires requires(const Env& env, const GetTolerance& query) { env.query(query); }
    [[nodiscard]] constexpr auto operator()(const Env& env) const noexcept -> double {
        return env.query(*this);
    }

    [[nodiscard]] static consteval auto query(stdexec::forwarding_query_t) noexcept -> bool { return true; }
};

inline constexpr GetTolerance get_tolerance{};

[[nodiscard]] auto joinable_ends(std::span<const double> gaps) {
    return stdexec::read_env(get_tolerance) | stdexec::then([gaps](double tolerance) noexcept { return std::ranges::count_if(gaps, [tolerance](double gap) { return gap <= tolerance; }); });
}

auto main() -> int {
    const std::array gaps{0.0004, 0.02, 0.0009};
    if (const auto joined = stdexec::sync_wait(stdexec::write_env(joinable_ends(gaps), stdexec::prop{get_tolerance, 0.001}))) {
        std::println("{} joinable ends", std::get<0>(*joined));
    }
}
```

`read_env(get_tolerance)` completes with its receiver environment's answer, and `then` projects it. `write_env` answers queries for its child alone and shadows the outer environment, so a host sets Rhino's model tolerance (`CRhinoDoc::AbsoluteTolerance`) once around a whole pipeline.

- `stdexec::prop` holds one query's answer, and `stdexec::env` joins more than one, the first answering a query winning
- Queries are callable types whose `operator()` calls `env.query(*this)`, and adaptors forward to their child only queries whose `query(forwarding_query_t)` answers `true`
- Values every step reads (a tolerance, a unit scale, a device) become a query, and a value one step reads stays its parameter

## [05]-[SCOPES]

Work owed at every exit of a scope belongs to the destructor of an owner declared where that work becomes owed, and reverse declaration order closes nested scopes:

```cpp rhino
#include <cstdint>
#include <expected>

enum class Refusal : std::uint8_t {
    Declined,
};

class UndoRecord {
public:
    UndoRecord(CRhinoDoc& document, const wchar_t* action)
        : document_{document}, serial_{document.BeginUndoRecordEx(action)} {}

    UndoRecord(const UndoRecord&) = delete ("an undo record ends once");
    auto operator=(const UndoRecord&) -> UndoRecord& = delete ("an undo record ends once");

    ~UndoRecord() { document_.EndUndoRecord(serial_); }

private:
    CRhinoDoc& document_;
    unsigned int serial_;
};

[[nodiscard]] auto add_span(CRhinoDoc& document, const ON_Line& baseline) -> std::expected<void, Refusal> {
    const UndoRecord record{document, L"Arch"};
    return document.AddCurveObject(baseline) != nullptr ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
}
```

Changes outside a command (a modeless properties page) open their own undo record, as `rhinoSdkDoc.h` describes, and `record` closes it on every path out of `add_span`, its refusal included. `BeginUndoRecordEx` returns 0 while a record is open, and `EndUndoRecord` ends a record by its serial, so a nested owner ends nothing and the outer record holds every edit.

Senders extend a scope across asynchronous work:
- `let_value` keeps its predecessor's values in its operation state until the returned sender completes, and passes them by reference for that sender to borrow
- `exec::finally(work, cleanup)` starts `cleanup` once `work` completes in any way, then forwards that completion, and `cleanup` completes with `set_value()` alone
- Work started without awaiting joins a `stdexec::counting_scope` through `spawn`, and its owner joins the scope before it ends, as a scope destroyed while busy calls `std::terminate`
- `spawn` accepts only senders without error completions, so spawned work handles its failures before it ends
- `exec::start_detached` gives work no owner, so nothing joins it before the objects it reads end

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <cstdlib>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

[[nodiscard]] auto rendered_tiles() -> std::vector<std::vector<float>>;

auto encode_preview(std::span<const float> tile) noexcept -> void;

auto main() -> int {
    exec::static_thread_pool pool{2};
    stdexec::counting_scope scope;
    for (std::vector<float> tile : rendered_tiles() | std::views::as_rvalue) {
        stdexec::spawn(stdexec::starts_on(pool.get_scheduler(), stdexec::just(std::move(tile)) | stdexec::then([](const std::vector<float>& pixels) noexcept { encode_preview(pixels); })),
                       scope.get_token());
    }
    return stdexec::sync_wait(scope.join()) ? EXIT_SUCCESS : EXIT_FAILURE;
}
```

Each tile moves into its operation state, so spawned work owns its pixels, and `join` completes once the last association ends. `counting_scope::request_stop` reaches every associated sender, so tiles an owner cancels complete stopped while still queued on a pool, and `simple_counting_scope` joins the same way without a stop source.

## [06]-[POLICIES]

Libraries complete with their refusal, and the application composes each policy around them:

| [INDEX] | [POLICY]                          | [FORM]                                                                          |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Every failure of independent work | Children complete with `std::expected` values under `when_all`                  |
|  [02]   | First failure ends the rest       | Children lift refusals onto the error channel under `when_all`                  |
|  [03]   | Fallback to a lower-priority path | `let_error` returning the alternative sender                                    |
|  [04]   | Cancellation an owner requests    | `inplace_stop_source` token through `write_env`, `counting_scope::request_stop` |
|  [05]   | Stop as a value or an error       | `stopped_as_optional`, `stopped_as_error`                                       |

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <span>
#include <tuple>

enum class Refusal : std::uint8_t {
    Empty,
    Degenerate,
};

struct Range {
    float minimum;
    float maximum;
};

[[nodiscard]] auto range_of(std::span<const float> plane) noexcept -> std::expected<Range, Refusal> {
    if (plane.empty()) {
        return std::unexpected{Refusal::Empty};
    }
    const auto [minimum, maximum] = std::ranges::minmax(plane);
    return minimum < maximum ? std::expected<Range, Refusal>{Range{.minimum = minimum, .maximum = maximum}} : std::unexpected{Refusal::Degenerate};
}

template <stdexec::scheduler Scheduler, std::same_as<std::span<const float>>... Planes>
[[nodiscard]] auto plane_ranges(Scheduler scheduler, Planes... planes) {
    return stdexec::when_all(stdexec::starts_on(scheduler, stdexec::just(planes) | stdexec::then(range_of))...);
}

auto main() -> int {
    exec::static_thread_pool pool{3};
    const std::array red{0.1F, 0.9F};
    const std::array green{0.4F, 0.4F};
    const std::array blue{0.2F, 0.7F};
    const auto measured = stdexec::sync_wait(plane_ranges(pool.get_scheduler(), std::span<const float>{red}, std::span<const float>{green}, std::span<const float>{blue}));
    return measured && std::apply([](const auto&... range) { return (range.has_value() && ...); }, *measured) ? EXIT_SUCCESS : EXIT_FAILURE;
}
```

Every child of `plane_ranges` completes with a value, so every child runs and `measured` holds each outcome, with `Degenerate` for the flat green plane. Children completing with an error instead make `when_all` request stop on their siblings and complete with the first error, and later errors drop.

- Libraries hold no hidden alternative path, so a host lacking a capability (a GPU path Rhino disallows) sees the refusal in place of a slower copy
- Retries wrap only a failure its source documents as transient, under a bound the application passes, as a refusal repeats on every attempt
- Stop requests reach work through its stop token: schedulers complete queued work stopped, and a long step reads `get_stop_token` between units of work
- `let_error` consumes the error completions it handles, so only errors of the sender it returns reach later steps
