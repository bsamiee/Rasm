# [RESULTS]

Covers outcome flows, from validation rules to entry points and defects.

## [01]-[VALIDATION]

Rules read one subject and return `std::expected<void, Error>`, and an operation runs its rules before its first write. Rules reading the subject alone run together and report every violation, and a rule reading what an earlier rule proved binds after it through `and_then`:

```cpp
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>
#include <vector>

namespace imaging {

enum class Error : std::uint8_t {
    OutOfRange,
    Degenerate,
    Miscounted,
};

struct Rgb {
    float red;
    float green;
    float blue;
};

struct CubeHeader {
    std::uint32_t size;
    Rgb domain_min;
    Rgb domain_max;
};

constexpr auto check_size(const CubeHeader& header) noexcept -> std::expected<void, Error> {
    return header.size >= 2 && header.size <= 256 ? std::expected<void, Error>{} : std::unexpected{Error::OutOfRange};
}

constexpr auto check_domain(const CubeHeader& header) noexcept -> std::expected<void, Error> {
    const Rgb& low = header.domain_min;
    const Rgb& high = header.domain_max;
    return low.red < high.red && low.green < high.green && low.blue < high.blue ? std::expected<void, Error>{} : std::unexpected{Error::Degenerate};
}

constexpr auto check_count(const CubeHeader& header, std::size_t samples) noexcept -> std::expected<void, Error> {
    return std::size_t{header.size} * header.size * header.size == samples ? std::expected<void, Error>{} : std::unexpected{Error::Miscounted};
}

constexpr auto validate(const CubeHeader& header, std::size_t samples) -> std::expected<void, std::vector<Error>> {
    const std::array checks{check_size(header).and_then([&] { return check_count(header, samples); }), check_domain(header)};
    auto errors = checks | std::views::filter([](const auto& check) { return !check; }) | std::views::transform([](const auto& check) { return check.error(); }) | std::ranges::to<std::vector>();
    return errors.empty() ? std::expected<void, std::vector<Error>>{} : std::unexpected{std::move(errors)};
}

}
```

Adobe's Cube LUT specification bounds `LUT_3D_SIZE` to 2 through 256 and requires each `DOMAIN_MIN` component below its `DOMAIN_MAX`, so `check_count` binds after `check_size` and cubes a bounded size, and `check_domain` runs whatever `check_size` returns. Initializing `checks` evaluates each rule once in order, and the views read stored outcomes, where a `filter` over a `transform` calling each rule calls it again for every stage dereferencing it.

- Rules check one fact and take each tolerance and limit their caller chooses as a parameter, a format bound staying in its rule
- Structural rules bind before rules reading external state (a handle lookup, a file), so a malformed request costs no lookup
- Values every rule accepted become a constrained type whose factory runs the rules, and later steps check nothing again
- Use `references/types.md` for constrained values and their factories
- Use `references/functions.md` for rule tables a first match decides

## [02]-[WORKFLOWS]

Dependent steps chain through `std::expected` members, a failed step skips each later one, and each step returns what its successor reads:

```cpp
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>

namespace imaging {

enum class Error : std::uint8_t {
    Missing,
    Truncated,
    Empty,
};

struct Chunk {
    std::array<char, 4> type;
    std::span<const std::byte> data;
};

struct Header {
    std::uint32_t width;
    std::uint32_t height;
};

constexpr auto big_endian(std::span<const std::byte, 4> field) noexcept -> std::uint32_t {
    return std::ranges::fold_left(field, std::uint32_t{0}, [](std::uint32_t word, std::byte part) { return (word << 8U) | std::to_integer<std::uint32_t>(part); });
}

constexpr auto find_chunk(std::span<const Chunk> chunks, const std::array<char, 4>& type) -> std::expected<std::reference_wrapper<const Chunk>, Error> {
    const auto found = std::ranges::find(chunks, type, &Chunk::type);
    return found != chunks.end() ? std::expected<std::reference_wrapper<const Chunk>, Error>{*found} : std::unexpected{Error::Missing};
}

constexpr auto header_of(const Chunk& chunk) -> std::expected<Header, Error> {
    return chunk.data.size() >= 8 ? std::expected<Header, Error>{Header{.width = big_endian(chunk.data.first<4>()), .height = big_endian(chunk.data.subspan<4, 4>())}}
                                  : std::unexpected{Error::Truncated};
}

constexpr auto drawn(Header header) -> std::expected<Header, Error> { return header.width != 0 && header.height != 0 ? std::expected<Header, Error>{header} : std::unexpected{Error::Empty}; }

constexpr auto texels(std::span<const Chunk> chunks) -> std::expected<std::uint64_t, Error> {
    return find_chunk(chunks, {'I', 'H', 'D', 'R'}).and_then(header_of).and_then(drawn).transform([](Header header) { return std::uint64_t{header.width} * header.height; });
}

}
```

Each step names the error its call implies and hands its successor a narrower value: a chunk of a file, its header, a header with texels.

- `and_then` rejects a step returning another error type at compile time, so a workflow fixes its error before composing
- Steps from another package enter through `transform_error`, which maps their error onto the workflow's
- Borrows inside an outcome are `std::reference_wrapper<T>`, as `std::expected` takes no reference, and steps keep their `const T&` parameter
- Steps reading more than one earlier value nest inside the binder of the first
- `value_or` evaluates its argument before the call, so a default costing work comes from `or_else`
- `and_then` on `std::expected<void, E>` takes a nullary callable, and `transform` with a callable returning `void` yields `std::expected<void, E>`
- Conditionals name `std::expected` on the value side, as a bare value and `std::unexpected` share no common type

## [03]-[ACCUMULATION]

Elements of a collection each produce an outcome, and the collection returns every value or every failure with its position:

```cpp
#include <charconv>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

namespace imaging {

enum class Error : std::uint8_t {
    Malformed,
    OutOfRange,
};

struct SampleError {
    std::size_t index;
    Error error;
};

struct Partition {
    std::vector<float> values;
    std::vector<SampleError> errors;
};

inline auto parse_sample(std::string_view line) noexcept -> std::expected<float, Error> {
    float value{};
    const auto [end, code] = std::from_chars(std::to_address(line.begin()), std::to_address(line.end()), value);
    return code == std::errc::result_out_of_range || (code == std::errc{} && !std::isfinite(value)) ? std::unexpected{Error::OutOfRange}
           : code != std::errc{} || end != std::to_address(line.end())                              ? std::unexpected{Error::Malformed}
                                                                                                    : std::expected<float, Error>{value};
}

inline auto parse_samples(std::span<const std::string_view> lines) -> std::expected<std::vector<float>, std::vector<SampleError>> {
    Partition partition;
    for (const auto [index, line] : std::views::zip(std::views::indices(lines.size()), lines)) {
        if (const auto sample = parse_sample(line)) {
            partition.values.push_back(*sample);
        } else {
            partition.errors.push_back({.index = index, .error = sample.error()});
        }
    }
    return partition.errors.empty() ? std::expected<std::vector<float>, std::vector<SampleError>>{std::move(partition.values)} : std::unexpected{std::move(partition.errors)};
}

}
```

One-component `.spi1d` LUTs hold one sample per line. `std::from_chars` allocates nothing and reads no locale, and it accepts `inf` and `nan`, which `parse_sample` answers as `OutOfRange` beside magnitudes outside `float`. The loop fills a local aggregate, as `std::ranges::fold_left` moves an owning accumulator in and out at every step.

- Code Xcode's libc++ builds holds no non-void `std::expected` in a container or view, as `==` between iterators naming one fails to compile
- Its `operator==(const expected&, const T2&)` takes the outcome without deducing it, so the constraint depends on itself (LLVM issue 160431)
- `std::expected<void, E>` declares no such operator, so an array of rule outcomes builds under every library
- Callers continuing past faulty elements read both vectors of the partition, and callers needing every element take the outcome
- Positions name an element in its collection, and a caller holding a file's header offset turns an index into a line number

## [04]-[FOREIGN_FAILURES]

Dependencies report failure in their own form, and each form becomes an outcome at the call returning it:

| [INDEX] | [REPORT]                                        | [ENTRY]                                                         |
| :-----: | :---------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `std::error_code&` overload (`std::filesystem`) | Code kept as the error's cause                                  |
|  [02]   | `errno` after a C call                          | `std::error_code{errno, std::generic_category()}` read next     |
|  [03]   | `nullptr`, `false`, or 0 (vendor SDK)           | Error chosen at the call                                        |
|  [04]   | `nil` or `NO` beside an `NSError**` (Cocoa)     | Error chosen from the return, `NSError` read after it alone     |
|  [05]   | Exception from a call no other overload serves  | One function catching each type a caller responds to            |
|  [06]   | `NSException`                                   | Each precondition the header documents, checked before the call |

```cpp
#include <cstdint>
#include <expected>
#include <filesystem>
#include <system_error>

namespace imaging {

enum class Error : std::uint8_t {
    Unreadable,
};

struct FileError {
    Error error;
    std::filesystem::path subject;
    std::error_code cause;
};

inline auto write_time(const std::filesystem::path& file) noexcept -> std::expected<std::filesystem::file_time_type, std::error_code> {
    std::error_code cause;
    const std::filesystem::file_time_type time = std::filesystem::last_write_time(file, cause);
    return cause ? std::unexpected{cause} : std::expected<std::filesystem::file_time_type, std::error_code>{time};
}

inline auto is_stale(const std::filesystem::path& source, const std::filesystem::path& baked) -> std::expected<bool, FileError> {
    return write_time(source)
        .transform_error([&source](std::error_code cause) { return FileError{.error = Error::Unreadable, .subject = source, .cause = cause}; })
        .and_then([&baked](std::filesystem::file_time_type source_time) {
            return write_time(baked).transform([source_time](std::filesystem::file_time_type baked_time) { return baked_time < source_time; }).or_else([&baked](std::error_code cause) {
                return cause == std::errc::no_such_file_or_directory ? std::expected<bool, FileError>{true} : std::unexpected{FileError{.error = Error::Unreadable, .subject = baked, .cause = cause}};
            });
        });
}

}
```

`std::filesystem::last_write_time` reports through its `std::error_code&` overload and throws nothing. `transform_error` adds the subject a code lacks, `or_else` turns one foreign condition (no baked file yet) into a value, and every other code stays a `FileError` naming its file. `is_stale` nests one level, as its last step reads both times.

- Callers branching on a foreign condition compare the kept code against `std::errc` (`error.cause == std::errc::permission_denied`), and no error restates it
- Cocoa states success through the return alone, and its `NSError` holds a domain and code a caller tests, never its message text
- Throwing calls sit in one function whose `catch` clauses map each exception type a caller responds to onto an error, the dependency's base type last
- Cocoa signals programmer error with `NSException` and recovers from none, as Clang's ARC specification states, so `.mm` units catch none
- Lookups returning `nullptr` become `Missing` at their call, as a later step reading a null pointer has lost which lookup failed

## [05]-[MESSAGES]

Text derives from typed values in one `std::formatter` specialization per error type, and a call site formats the value alone:

```cpp
#include <cstddef>
#include <cstdint>
#include <format>
#include <string_view>
#include <utility>

namespace imaging {

enum class Error : std::uint8_t {
    Malformed,
    OutOfRange,
};

constexpr auto label(Error error) noexcept -> std::string_view {
    switch (error) {
    case Error::Malformed:
        return "malformed number";
    case Error::OutOfRange:
        return "outside the finite range";
    }
    std::unreachable();
}

struct SampleError {
    std::size_t index;
    Error error;
};

}

template <>
struct std::formatter<imaging::Error> : std::formatter<std::string_view> {
    auto format(imaging::Error error, std::format_context& context) const -> std::format_context::iterator { return std::formatter<std::string_view>::format(imaging::label(error), context); }
};

template <>
struct std::formatter<imaging::SampleError> {
    static constexpr auto parse(std::format_parse_context& context) -> std::format_parse_context::iterator { return context.begin(); }

    static auto format(const imaging::SampleError& failure, std::format_context& context) -> std::format_context::iterator {
        return std::format_to(context.out(), "sample {}: {}", failure.index, failure.error);
    }
};
```

- `label` spells each error's text once beside its enumeration, and `-Wswitch` names an enumerator without a case
- Enumeration formatters inherit `std::formatter<std::string_view>`, so width and fill apply to the label
- Aggregate formatters define `parse` to accept an empty spec alone, so `std::format`'s compile-time check rejects a spec its formatter ignores
- Fields print through their type's formatter, `std::error_code` through `message()` and `std::filesystem::path` through `string()`, as libc++ formats neither

## [06]-[ENTRY_POINTS]

Entry points decode their input once, run their workflow, and translate its outcome to their caller's vocabulary in one place, as imperative code at a system boundary. Processes print their failure and return an exit status:

```cpp
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <expected>
#include <print>
#include <ranges>
#include <span>
#include <string_view>
#include <system_error>
#include <vector>

namespace imaging {

auto read_samples(std::span<const std::string_view> files) -> std::expected<std::vector<float>, std::error_code>;

namespace {

auto report(std::string_view failure) noexcept -> int try {
    std::println(stderr, "{}", failure);
    return EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}

}

}

auto main(int count, char** values) -> int try {
#pragma clang unsafe_buffer_usage begin
    const std::span arguments{values, static_cast<std::size_t>(count)};
#pragma clang unsafe_buffer_usage end
    const auto files = arguments | std::views::drop(1) | std::views::transform([](const char* value) { return std::string_view{value}; }) | std::ranges::to<std::vector>();
    const auto samples = imaging::read_samples(files);
    if (!samples) {
        return imaging::report(samples.error().message());
    }
    std::println("{} samples", samples->size());
    return EXIT_SUCCESS;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

`argv` arrives as a pointer and a count, so one `unsafe_buffer_usage` region holds the `std::span` built from them. Standard members `main` reaches throw (`std::ranges::to` allocating, `std::println` on a short write, a thread pool's constructor), and an exception leaving `main` ends the process with its text and a crash report. `main` is a function `try` block where a process answers with a status instead, and its handler prints `what()` through a `noexcept` function.

- Handlers that return a status and drop the text remove the one diagnosis the process had
- `bugprone-exception-escape` reports `std::println` inside the handler of `main`, as that call can throw again, so `report` holds it
- Entry points test an outcome once and read its value through `*` or `->` after that test, where a step inside a workflow binds
- C entries lower their workflow's outcome onto the result form their interface takes, so no error type crosses one
- Use `references/c-abi.md` for a status enumeration and the functions lowering an outcome onto it

## [07]-[DEFECTS]

Defects end the process where they are found, with a category and a message a debugger and a crash report show:

```cpp
#include <cstddef>
#include <span>

namespace imaging {

[[noreturn, gnu::cold]] inline auto unordered_plan() noexcept -> void { __builtin_verbose_trap("imaging", "plan read before its nodes were ordered"); }

constexpr auto slot_of(std::span<const std::size_t> order, std::size_t node) noexcept -> std::size_t {
    if (node >= order.size()) {
        unordered_plan();
    }
    return order[node];
}

}
```

`slot_of` states a precondition that only its caller's bug violates, so its return type holds no failure a correct caller could handle:
- Expected failures come from input, the environment, or a peer, and a caller that cannot act on one receives a trap in place of an `expected`
- Messages name a violated rule in constant text, as `__builtin_verbose_trap` takes string literals alone, and a build keeps them in its debug info
- Checks run in every build, as `assert` compiles away under `NDEBUG` and leaves the state it guards
- Hardened libc++ checks end in a trap, and `-D_LIBCPP_ASSERTION_SEMANTIC=_LIBCPP_ASSERTION_SEMANTIC_ENFORCE` makes them abort with their message, which libc++ 22 accepts under `-fexperimental-library` alone
- Hot loops check a span once before the loop, and hardened containers check what the span holds
- Constant evaluation reaching a trap fails to compile, so one function serves both
- C++26 contracts take the trap's place once every compiler of the code implements them, at the same site in the same form
- Libraries install no terminate handler, signal handler, or crash reporter, as each belongs to the process
