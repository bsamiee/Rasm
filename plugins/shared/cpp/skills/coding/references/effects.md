# [EFFECTS]

Covers side effects at a boundary, from a pure core to the form deferred work and its policies take.

## [01]-[ISOLATION]

Functions are pure when their result depends on their arguments alone and they change nothing a caller observes. Hidden inputs make a function impure, and writes to them, files, logs, documents, and device commands are its hidden outputs:

| [INDEX] | [SOURCE]         | [MEMBERS]                                                | [REPORTED_BY]                                        |
| :-----: | :--------------- | :------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Function state   | `static` and `thread_local` locals, `mutable` lambdas    | Query check                                          |
|  [02]   | Mutable globals  | Namespace-scope variables                                | `cppcoreguidelines-avoid-non-const-global-variables` |
|  [03]   | Process state    | `std::getenv`, working directory, global locale          | Query check                                          |
|  [04]   | Time and entropy | `std::chrono::steady_clock::now()`, `std::random_device` | Query check                                          |
|  [05]   | Host singletons  | Active document, default device                          | Review                                               |

Functions reading a hidden input take its value as a parameter, and functions writing a hidden output split into a pure computation returning what to write and a boundary performing the write:

```cpp
#include <algorithm>
#include <concepts>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

namespace imaging {

struct Tile {
    std::uint32_t texture;
    std::uint32_t last_frame;
};

constexpr auto retired(std::span<const Tile> tiles, std::uint32_t frame, std::uint32_t lifetime) -> std::vector<std::uint32_t> {
    return tiles | std::views::filter([frame, lifetime](const Tile& tile) { return frame - tile.last_frame > lifetime; }) | std::views::transform(&Tile::texture) | std::ranges::to<std::vector>();
}

template <std::invocable<std::uint32_t> Free>
auto free_retired(std::span<const Tile> tiles, std::uint32_t frame, std::uint32_t lifetime, Free release) -> void {
    std::ranges::for_each(retired(tiles, frame, lifetime), release);
}

}
```

`retired` reads its arguments alone, and `free_retired` holds the one effect, a release per texture `retired` named:
- Calculation and mutation of one object split: the calculation returns the change, and its caller applies it
- Host callbacks perform effects alone, every value they draw or write computed outside them

## [02]-[INJECTION]

Dependencies arrive in the narrowest form a consumer reads:

| [INDEX] | [DEPENDENCY]                                      | [FORM]                                                        |
| :-----: | :------------------------------------------------ | :------------------------------------------------------------ |
|  [01]   | Instant, tolerance, or setting read once per call | Value parameter its entry point reads                         |
|  [02]   | Host resource (device, command buffer, document)  | Parameter from the caller                                     |
|  [03]   | Effect a step runs on demand                      | `std::invocable` parameter, a sender where it completes later |
|  [04]   | Context every step of a chain reads               | One aggregate by `const&`, an environment query in a sender   |
|  [05]   | Time inside deferred work (delay, deadline)       | Wait or scheduler parameter                                   |

```cpp
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <print>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

namespace imaging {

auto report(std::string_view failure) noexcept -> int;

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
    const std::array tiles{imaging::Tile{.index = 0, .rendered = now - std::chrono::seconds{3}}, imaging::Tile{.index = 1, .rendered = now}};
    std::println("{} tiles expired", imaging::expired_tiles(tiles, now, std::chrono::seconds{2}).size());
    return EXIT_SUCCESS;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

`main` reads the clock once, so every decision of the pass sees one instant, where a `now()` per tile drifts across a pass, and a replay passes recorded instants. Blocks of this skill holding a `main` declare `report`, which `results.md` defines.

## [03]-[SCOPES]

Work owed at every exit of a scope belongs to the destructor of an owner declared where that work becomes owed, and reverse declaration order closes nested scopes:

```cpp
#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <vector>

namespace imaging {

enum class Error : std::uint8_t {
    OutOfRange,
};

class Transaction {
public:
    explicit Transaction(std::vector<float>& samples)
        : samples_{samples}, before_{samples} {}

    Transaction(const Transaction&) = delete("a transaction ends in the scope that began it");
    Transaction(Transaction&&) = delete("a transaction ends in the scope that began it");
    auto operator=(const Transaction&) -> Transaction& = delete("a transaction ends in the scope that began it");
    auto operator=(Transaction&&) -> Transaction& = delete("a transaction ends in the scope that began it");

    ~Transaction() {
        if (before_) {
            samples_.swap(*before_);
        }
    }

    auto commit() noexcept -> void { before_.reset(); }

private:
    std::vector<float>& samples_;
    std::optional<std::vector<float>> before_;
};

inline auto apply(std::vector<float>& samples, std::span<const float> gains) -> std::expected<void, Error> {
    Transaction transaction{samples};
    for (const float gain : gains) {
        for (float& sample : samples) {
            sample *= gain;
            if (!std::isfinite(sample)) {
                return std::unexpected{Error::OutOfRange};
            }
        }
    }
    transaction.commit();
    return {};
}

}
```

`apply` restores its samples on every path that returns before `commit`, as the owner holds the state a write replaces:
- Owners of work a scope owes delete copy and move with a reason, as that work belongs to the declaring scope, where a resource owner moves
- Compensation of a completed step is an owner per step, and their reverse destruction order undoes the latest first
- Use `references/ownership.md` for the reference member and the five special members such an owner declares

## [04]-[DEFERRED_WORK]

Deferred work takes the form its surrounding code runs on, and a program holds one of them:

| [INDEX] | [FORM]                           | [FITS]                                   | [COST]                              |
| :-----: | :------------------------------- | :--------------------------------------- | :---------------------------------- |
|  [01]   | Host's task system               | Code inside an engine or application     | Host's thread and lifetime rules    |
|  [02]   | `std::jthread` with a stop token | One long-lived worker                    | Thread per worker                   |
|  [03]   | Sender (`stdexec`)               | Composed steps, structured joins         | Package, compile time, sender types |
|  [04]   | Coroutine task                   | Dependent steps read as straight code    | Frame allocation, suspension points |
|  [05]   | Callable returned to the caller  | One step a caller runs on its own thread | Caller orders the steps             |

- Work described as a value runs where its consumer chooses, and starts once its consumer starts it
- Forms mix at one boundary alone, the adapter that joins one to the other
- Use `references/senders.md` for senders, and `references/coroutines.md` for tasks

## [05]-[POLICIES]

Libraries complete with their error, and the application composes each policy around them:

| [INDEX] | [POLICY]                          | [FORM]                                                       |
| :-----: | :-------------------------------- | :----------------------------------------------------------- |
|  [01]   | Every failure of independent work | Outcomes collected, each with its position                   |
|  [02]   | First failure ends the rest       | Stop request to the work still running                       |
|  [03]   | Fallback to a lower-priority path | `or_else` returning the alternative outcome                  |
|  [04]   | Retry on a schedule               | Attempt repeated per delay of a bounded schedule             |
|  [05]   | Deadline                          | Wait until an instant, then a stop request                   |
|  [06]   | Compensation                      | Owner per completed step, undone in reverse unless committed |
|  [07]   | Cancellation an owner requests    | `std::stop_source`, its token read between units of work     |
|  [08]   | Duplicate requests                | Cache transition answering the outcome of one request        |

```cpp
#include <chrono>
#include <concepts>
#include <functional>
#include <span>
#include <type_traits>

namespace transport {

template <std::invocable Attempt, std::predicate<const typename std::invoke_result_t<Attempt&>::error_type&> Transient, std::invocable<std::chrono::milliseconds> Wait>
auto retry(Attempt attempt, std::span<const std::chrono::milliseconds> delays, Transient transient, Wait wait) -> std::invoke_result_t<Attempt&> {
    auto outcome = std::invoke(attempt);
    for (const std::chrono::milliseconds delay : delays) {
        if (outcome || !std::invoke(transient, outcome.error())) {
            break;
        }
        std::invoke(wait, delay);
        outcome = std::invoke(attempt);
    }
    return outcome;
}

}
```

`retry` runs an attempt once and once more per delay, and stops at a success or at an error `transient` calls final. Its schedule is a bounded list, and its wait is a parameter, so a test passes one that records:
- Retries wrap only a failure its source documents as transient, as any other repeats on every attempt
- Delays grow and take jitter where more than one caller retries one service, as equal delays arrive together
- Libraries hold no hidden alternative path, so a host lacking a capability sees the error in place of a slower copy
- Attempts with side effects are idempotent, or hold a key their service deduplicates on
