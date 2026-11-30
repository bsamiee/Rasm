# [EFFECTS]

Covers side effects at a boundary, from a pure core to the sender a host starts once.

## [01]-[ISOLATION]

Functions are pure when their result depends on their arguments alone and they change nothing a caller observes. Hidden inputs make a function impure, and writes to them, files, logs, documents, and GPU commands are its hidden outputs:

| [INDEX] | [SOURCE]         | [MEMBERS]                                                  | [REPORTED_BY]                                        |
| :-----: | :--------------- | :--------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Function state   | `static` and `thread_local` locals, `mutable` lambdas      | `custom-static-local-state`, `custom-lambda-state`   |
|  [02]   | Mutable globals  | Namespace-scope variables                                  | `cppcoreguidelines-avoid-non-const-global-variables` |
|  [03]   | Process state    | `std::getenv`, working directory, global locale            | `custom-ambient-input`                               |
|  [04]   | Time and entropy | `std::chrono::steady_clock::now()`, `std::random_device`   | `custom-ambient-input`                               |
|  [05]   | Host singletons  | `RhinoApp().ActiveDoc()`, `MTLCreateSystemDefaultDevice()` | Review                                               |

Functions reading a hidden input take its value as a parameter, and functions writing a hidden output split into a pure computation returning what to write and a boundary performing the write:

```cpp rhino
#include <vector>

namespace rasm::rhino {

inline auto handles(const ON_Line& baseline, const ON_3dVector& up, double rise) -> std::vector<ON_Line> {
    const ON_3dPoint midpoint = baseline.Midpoint();
    return {baseline, ON_Line{midpoint, midpoint + (rise * up)}};
}

class HandleConduit final : public CRhinoDisplayConduit {
public:
    HandleConduit(const ON_Line& baseline, const ON_3dVector& up, double rise)
        : CRhinoDisplayConduit{CSupportChannels::SC_DRAWFOREGROUND}, handles_{handles(baseline, up, rise)} {}

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT, bool&) -> bool override {
        for (const ON_Line& handle : handles_) {
            pipeline.DrawLine(handle.from, handle.to);
        }
        return true;
    }

private:
    std::vector<ON_Line> handles_;
};

}
```

`handles` reads its arguments alone, so it runs once per arch state and outside any frame, and `ExecConduit` holds the frame's one effect, a `DrawLine` per handle:
- Calculation and mutation of one object split: the calculation returns the change, and its caller applies it
- Host callbacks perform effects alone, every value they draw or write computed outside them

## [02]-[INJECTION]

Dependencies arrive in the narrowest form a consumer reads:

| [INDEX] | [DEPENDENCY]                                      | [FORM]                                                         |
| :-----: | :------------------------------------------------ | :------------------------------------------------------------- |
|  [01]   | Instant, tolerance, or setting read once per call | Value parameter its entry point reads                          |
|  [02]   | Host resource (device, command buffer, document)  | Parameter from the caller                                      |
|  [03]   | Effect a step runs on demand                      | `std::invocable` parameter, a sender where it completes later  |
|  [04]   | Context every step of a sender reads              | Environment query                                              |
|  [05]   | Time inside sender work (delay, deadline)         | Timed scheduler parameter, `exec::now`, `exec::schedule_after` |

```cpp
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <print>
#include <ranges>
#include <span>
#include <vector>

namespace rasm::imaging {

namespace {

struct Tile {
    std::uint32_t index;
    std::chrono::steady_clock::time_point rendered;
};

auto expired_tiles(std::span<const Tile> tiles, std::chrono::steady_clock::time_point now, std::chrono::steady_clock::duration lifetime) -> std::vector<std::uint32_t> {
    return tiles | std::views::filter([now, lifetime](const Tile& tile) { return now - tile.rendered > lifetime; }) | std::views::transform(&Tile::index) | std::ranges::to<std::vector>();
}

}

}

auto main() -> int try {
    const auto now = std::chrono::steady_clock::now();
    const std::array tiles{rasm::imaging::Tile{.index = 0, .rendered = now - std::chrono::seconds{3}}, rasm::imaging::Tile{.index = 1, .rendered = now}};
    std::println("{} tiles expired", rasm::imaging::expired_tiles(tiles, now, std::chrono::seconds{2}).size());
    return EXIT_SUCCESS;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`main` reads the clock once, so every decision of the pass sees one instant, where a `now()` per tile drifts across a pass, and a replay passes recorded instants:
- Metal resources serve their creating device alone (`MTLResource.h`), so packages take their caller's device, never `MTLCreateSystemDefaultDevice()`
- `rhinoSdkApp.h` marks `ActiveDoc()` for removal, so code reads the document its command, object, or caller names
- Modeless panels read the document `CRhinoDoc::ModelessUserInterfaceDocSerialNumber()` names (0 for none), again on each `event_type_modeless_ui_doc_changed`

## [03]-[DEFERRAL]

Senders describe work and run nothing until a consumer connects and starts them, where a `std::jthread` starts its callable at construction. Each step takes the member its signature names:

| [INDEX] | [STEP]                          | [MEMBER]                       |
| :-----: | :------------------------------ | :----------------------------- |
|  [01]   | Value to value                  | `then`                         |
|  [02]   | Value to sender                 | `let_value`                    |
|  [03]   | Error to value or sender        | `upon_error`, `let_error`      |
|  [04]   | Stopped to value or sender      | `upon_stopped`, `let_stopped`  |
|  [05]   | Start on or move to a scheduler | `starts_on`, `continues_on`    |
|  [06]   | Independent senders together    | `when_all`                     |
|  [07]   | One step over each index        | `bulk(stdexec::par, count, f)` |
|  [08]   | Completion at the host          | `sync_wait`                    |

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <expected>
#include <functional>
#include <span>
#include <tuple>

namespace rasm::imaging {

namespace {

enum class Refusal : std::uint8_t {
    Empty,
    Flat,
};

struct Range {
    float minimum;
    float maximum;
};

auto range_of(std::span<const float> plane) noexcept -> std::expected<Range, Refusal> {
    if (plane.empty()) {
        return std::unexpected{Refusal::Empty};
    }
    const auto [minimum, maximum] = std::ranges::minmax(plane);
    return minimum < maximum ? std::expected<Range, Refusal>{Range{.minimum = minimum, .maximum = maximum}} : std::unexpected{Refusal::Flat};
}

auto normalize(std::span<float> plane, Range range) noexcept -> void {
    std::ranges::transform(plane, plane.begin(), [range](float sample) { return (sample - range.minimum) / (range.maximum - range.minimum); });
}

template <stdexec::scheduler Scheduler>
auto normalization(Scheduler scheduler, std::span<float> plane) {
    return stdexec::starts_on(scheduler, stdexec::just(plane) | stdexec::then([](std::span<float> samples) noexcept { return range_of(samples).transform(std::bind_front(normalize, samples)); }));
}

}

}

auto main() -> int try {
    exec::static_thread_pool pool{2};
    std::array samples{0.2F, 0.6F, 1.4F};
    const auto normalized = rasm::imaging::normalization(pool.get_scheduler(), samples);
    const auto outcome = stdexec::sync_wait(normalized);
    return outcome && std::get<0>(*outcome) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`normalized` describes the work, and nothing runs until `sync_wait` connects it, starts it, and drives a run loop on `main`'s thread until it completes. `range_of` refuses an empty or flat plane, and its refusal stays a `std::expected` value, so `transform` inside one `then` composes the dependent step and no error completion exists:
- Callables passed to adaptors are `noexcept`, as one that can throw adds `set_error_t(std::exception_ptr)` to its sender and every sender after it
- `then` takes a callable returning a value and `let_value` one returning a sender, as a sender `then` returns travels on as a value
- Refusals stay `std::expected` values, and a chain lifts them onto the error channel only where `when_all` or `let_error` reads it
- `sync_wait` throws an error's value, or calls `std::terminate` with exceptions off, so a root folds each error into a value through `upon_error` first
- `sync_wait` returns a disengaged `std::optional` for the stopped completion
- `sync_wait` runs a loop on its calling thread until completion, so it runs at a composition root alone, never on a pool or host main thread
- `when_all` takes one value completion per child and `sync_wait` one in total, and their `_with_variant` forms take more as a variant

## [04]-[ENVIRONMENT]

Receivers carry an environment answering queries, and a sender reads it once started, so work is described before its context exists and runs in the context its consumer supplies:

| [INDEX] | [QUERY]          | [ANSWERS]                                     |
| :-----: | :--------------- | :-------------------------------------------- |
|  [01]   | `get_stop_token` | Token a stop request reaches                  |
|  [02]   | `get_scheduler`  | Scheduler later work runs on                  |
|  [03]   | `get_allocator`  | Allocator for operation state `spawn` creates |

```cpp
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <cstdlib>
#include <exception>
#include <print>
#include <span>
#include <tuple>

namespace rasm::geometry {

namespace {

struct GetTolerance : stdexec::forwarding_query_t {
    template <typename Env>
        requires requires(const Env& env, const GetTolerance& query) { env.query(query); }
    constexpr auto operator()(const Env& env) const noexcept -> double {
        return env.query(*this);
    }
};

constexpr GetTolerance get_tolerance{};

auto joinable_ends(std::span<const double> gaps) {
    return stdexec::read_env(get_tolerance) | stdexec::then([gaps](double tolerance) noexcept { return std::ranges::count_if(gaps, [tolerance](double gap) { return gap <= tolerance; }); });
}

}

}

auto main() -> int try {
    const std::array gaps{0.0004, 0.02, 0.0009};
    if (const auto joined = stdexec::sync_wait(stdexec::write_env(rasm::geometry::joinable_ends(gaps), stdexec::prop{rasm::geometry::get_tolerance, 0.001}))) {
        std::println("{} joinable ends", std::get<0>(*joined));
    }
    return EXIT_SUCCESS;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`read_env(get_tolerance)` completes with its receiver environment's answer, and `then` projects it. `write_env` answers the queries its environment holds for its child and passes every other query to the receiver's environment, so a host sets Rhino's model tolerance (`CRhinoDoc::AbsoluteTolerance()`) once around a whole pipeline:
- `stdexec::prop` holds one query's answer, and `stdexec::env` joins more than one, the first answering a query winning
- Queries are callable types with an `operator()` calling `env.query(*this)`
- Queries deriving from `forwarding_query_t` pass through adaptors filtering their child's environment (`exec::finally`, `exec::repeat_until`)
- Values every step reads (a tolerance, a unit scale, a device) become a query, and a value one step reads stays its parameter

## [05]-[SCOPES]

Work owed at every exit of a scope belongs to the destructor of an owner declared where that work becomes owed, and reverse declaration order closes nested scopes:

```cpp rhino
#include <cstdint>
#include <expected>

namespace rasm::rhino {

enum class Refusal : std::uint8_t {
    Declined,
};

class UndoRecord {
public:
    UndoRecord(CRhinoDoc& document, const ON_wString& action)
        : document_{document}, serial_{document.BeginUndoRecordEx(action.Array())} {}

    UndoRecord(const UndoRecord&) = delete("an undo record ends in the scope that began it");
    UndoRecord(UndoRecord&&) = delete("an undo record ends in the scope that began it");
    auto operator=(const UndoRecord&) -> UndoRecord& = delete("an undo record ends in the scope that began it");
    auto operator=(UndoRecord&&) -> UndoRecord& = delete("an undo record ends in the scope that began it");

    ~UndoRecord() { document_.EndUndoRecord(serial_); }

private:
    CRhinoDoc& document_;
    unsigned int serial_;
};

inline auto add_arch(CRhinoDoc& document, const ON_Arc& profile) -> std::expected<void, Refusal> {
    const UndoRecord record{document, L"Arch"};
    return document.AddCurveObject(profile) != nullptr ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
}

}
```

Changes outside a command (a modeless properties page) open their own undo record, as `rhinoSdkDoc.h` describes `BeginUndoRecordEx`, and `record` ends it on every path out of `add_arch`, its refusal included. `BeginUndoRecordEx` returns 0 while a record is open or undo is disabled, and an active record's serial is above 0 (`CurrentUndoRecordSerialNumber`), so a nested owner ends nothing and the outer record holds every edit:
- Owners of work a scope owes delete copy and move with a reason, as that work belongs to the declaring scope, where a resource owner moves
- Use `references/ownership.md` for the reference member and the five special members such an owner declares

Senders extend a scope across asynchronous work:
- `let_value` keeps its predecessor's values in its operation state until the sender it returns completes, and passes them by reference for that sender to borrow
- `exec::finally(work, cleanup)` runs `cleanup` after any completion of `work` and forwards it, and `cleanup` sends no value, its error or stop replacing it
- Work started without awaiting joins a `stdexec::counting_scope` through `stdexec::spawn`, as destroying a used scope unjoined calls `std::terminate`
- `spawn` takes senders with no error completion alone, so spawned work folds its failures into a value
- `stdexec::spawn_future` starts work whose result a later step reads, and returns a sender of that result
- `exec::start_detached` gives work no owner, so nothing joins it before the objects it reads end

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <cstdlib>
#include <exception>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

namespace rasm::imaging {

auto rendered_tiles() -> std::vector<std::vector<float>>;

auto encode_preview(std::span<const float> tile) noexcept -> void;

}

auto main() -> int try {
    exec::static_thread_pool pool{2};
    stdexec::counting_scope scope;
    for (std::vector<float> tile : rasm::imaging::rendered_tiles() | std::views::as_rvalue) {
        stdexec::spawn(
            stdexec::starts_on(pool.get_scheduler(), stdexec::just(std::move(tile)) | stdexec::then([](const std::vector<float>& pixels) noexcept { rasm::imaging::encode_preview(pixels); })),
            scope.get_token());
    }
    return stdexec::sync_wait(scope.join()) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

Each tile moves into its operation state, so spawned work owns its pixels, and `join` completes once the last association ends. `counting_scope::request_stop` reaches every associated sender, so tiles an owner cancels complete stopped while still queued on `exec::static_thread_pool`, and `simple_counting_scope` joins the same way without a stop source.

## [06]-[POLICIES]

Libraries complete with their refusal, and the application composes each policy around them:

| [INDEX] | [POLICY]                          | [FORM]                                                                          |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Every failure of independent work | Children complete with `std::expected` values under `when_all`                  |
|  [02]   | First failure ends the rest       | Children lift refusals onto the error channel under `when_all`                  |
|  [03]   | First completion wins             | `exec::when_any`, a deadline from `exec::schedule_after`                        |
|  [04]   | Fallback to a lower-priority path | `let_error` returning the alternative sender                                    |
|  [05]   | Cancellation an owner requests    | `inplace_stop_source` token through `write_env`, `counting_scope::request_stop` |
|  [06]   | Stop as a value or an error       | `stopped_as_optional`, `stopped_as_error`                                       |

```cpp
#include <exec/static_thread_pool.hpp>
#include <exec/variant_sender.hpp>
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <expected>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>

namespace rasm::imaging {

namespace {

enum class Refusal : std::uint8_t {
    Empty,
    Flat,
};

struct Range {
    float minimum;
    float maximum;
};

using Ranges = std::expected<std::array<Range, 3>, Refusal>;

auto range_of(std::span<const float> plane) noexcept -> std::expected<Range, Refusal> {
    if (plane.empty()) {
        return std::unexpected{Refusal::Empty};
    }
    const auto [minimum, maximum] = std::ranges::minmax(plane);
    return minimum < maximum ? std::expected<Range, Refusal>{Range{.minimum = minimum, .maximum = maximum}} : std::unexpected{Refusal::Flat};
}

template <typename Value, typename Error>
auto lift(std::expected<Value, Error> result) noexcept(std::is_nothrow_move_constructible_v<Value> && std::is_nothrow_move_constructible_v<Error>) {
    using Lifted = exec::variant_sender<decltype(stdexec::just(std::declval<Value>())), decltype(stdexec::just_error(std::declval<Error>()))>;
    return result ? Lifted{stdexec::just(*std::move(result))} : Lifted{stdexec::just_error(std::move(result).error())};
}

template <stdexec::scheduler Scheduler, std::same_as<std::span<const float>>... Planes>
auto plane_ranges(Scheduler scheduler, Planes... planes) {
    return stdexec::when_all(stdexec::starts_on(scheduler, stdexec::just(planes) | stdexec::then(range_of) | stdexec::let_value(lift<Range, Refusal>))...);
}

}

}

auto main() -> int try {
    exec::static_thread_pool pool{3};
    const std::array red{0.1F, 0.9F};
    const std::array green{0.4F, 0.4F};
    const std::array blue{0.2F, 0.7F};
    const auto ranges = stdexec::sync_wait(rasm::imaging::plane_ranges(pool.get_scheduler(), std::span<const float>{red}, std::span<const float>{green}, std::span<const float>{blue})
                                           | stdexec::then([](auto... found) noexcept { return rasm::imaging::Ranges{std::array{found...}}; })
                                           | stdexec::upon_error([](rasm::imaging::Refusal refusal) noexcept { return rasm::imaging::Ranges{std::unexpect, refusal}; }));
    return ranges && std::get<0>(*ranges) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`range_of` returns its refusal, and `lift` moves that refusal onto the error channel through an `exec::variant_sender` of `just` and `just_error`, as stdexec ships no adaptor from `std::expected`. Green's flat plane refuses `Flat`, so `when_all` requests stop on the children still queued, completes with that refusal, and drops any later one, and `upon_error` folds it into `Ranges` before `sync_wait`. Children whose `then` returns `std::expected` with no `lift` all run, and `when_all` completes with every outcome:
- Libraries hold no hidden alternative path, so a host lacking a capability (a GPU path Rhino disallows) sees the refusal in place of a slower copy
- Retries wrap only a failure its source documents as transient, under a bound the application passes, as a refusal repeats on every attempt
- `exec::when_any` completes as its first child does and stops the rest, so a deadline is a child refusing after `exec::schedule_after`
- `let_error` consumes the error completions it handles, so only errors of the sender it returns reach later steps
- `exec::static_thread_pool` completes a queued task stopped, and `exec::unless_stop_requested` skips its child once a stop request came first
- Long steps take `stdexec::read_env(stdexec::get_stop_token)` beside their inputs through `let_value` and test the token between units of work
