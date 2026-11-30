# [RESULTS]

Covers outcome flows, from validation rules to the entry points a host calls.

## [01]-[VALIDATION]

Rules read one subject and return `std::expected<void, Refusal>`, and an operation runs its rules before its first write. Rules reading the subject alone run together and report every violation, and a rule reading what an earlier rule proved binds after it through `and_then`:

```cpp
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

enum class Refusal : std::uint8_t {
    Range,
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

[[nodiscard]] constexpr auto check_size(const CubeHeader& header) noexcept -> std::expected<void, Refusal> {
    return header.size >= 2 && header.size <= 256 ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Range};
}

[[nodiscard]] constexpr auto check_domain(const CubeHeader& header) noexcept -> std::expected<void, Refusal> {
    const Rgb& low = header.domain_min;
    const Rgb& high = header.domain_max;
    return low.red < high.red && low.green < high.green && low.blue < high.blue ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Degenerate};
}

[[nodiscard]] constexpr auto check_count(const CubeHeader& header, std::size_t samples) noexcept -> std::expected<void, Refusal> {
    return std::size_t{header.size} * header.size * header.size == samples ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Miscounted};
}

[[nodiscard]] constexpr auto refusals(const CubeHeader& header, std::size_t samples) -> std::vector<Refusal> {
    const std::array checks{check_size(header).and_then([&] { return check_count(header, samples); }), check_domain(header)};
    return checks | std::views::filter([](const auto& check) { return !check.has_value(); }) | std::views::transform([](const auto& check) { return check.error(); }) | std::ranges::to<std::vector>();
}
```

Adobe's Cube LUT specification bounds `LUT_3D_SIZE` to 2 through 256, so `check_count` binds after `check_size` and cubes a bounded size, and `check_domain` runs whatever `check_size` returns. Initializing `checks` evaluates each rule once in order, and the views read stored outcomes, where a `filter` over a `transform` calling each rule calls it again for every stage dereferencing it.

- Rules take each limit or tolerance they read as a parameter and check one fact
- Structural rules bind before rules reading external state (a handle lookup, a file), so a malformed request costs no lookup
- Values built from a subject every rule accepted carry that acceptance in their type, and later steps check nothing again

## [02]-[WORKFLOWS]

Dependent steps chain through `std::expected` members, a failed step skips each later one, and each step returns the aggregate its successor reads:

```objective-c++
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <stdckdint.h>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>

enum class Refusal : std::uint8_t {
    Mismatched,
    Outside,
    Unsupported,
};

struct Layout {
    std::size_t rows;
    std::size_t columns;
    std::size_t element_size;
};

struct Selection {
    Layout layout;
    std::size_t kept;
};

[[nodiscard]] auto size_of(MPSDataType type) noexcept -> std::expected<std::size_t, Refusal> {
    const std::size_t size = MPSSizeofMPSDataType(type);
    return size != 0 ? std::expected<std::size_t, Refusal>{size} : std::unexpected{Refusal::Unsupported};
}

[[nodiscard]] auto layout_of(std::size_t buffer_bytes, std::size_t columns, std::size_t element_size) noexcept -> std::expected<Layout, Refusal> {
    std::size_t row_bytes{};
    return columns != 0 && !ckd_mul(&row_bytes, columns, element_size) && buffer_bytes % row_bytes == 0
               ? std::expected<Layout, Refusal>{Layout{.rows = buffer_bytes / row_bytes, .columns = columns, .element_size = element_size}}
               : std::unexpected{Refusal::Mismatched};
}

[[nodiscard]] constexpr auto select_k(const Layout& layout, std::size_t kept) noexcept -> std::expected<Selection, Refusal> {
    return kept != 0 && kept <= layout.columns ? std::expected<Selection, Refusal>{Selection{.layout = layout, .kept = kept}} : std::unexpected{Refusal::Outside};
}

[[nodiscard]] auto top_k(std::size_t buffer_bytes, MPSDataType type, std::size_t columns, std::size_t kept) noexcept -> std::expected<Selection, Refusal> {
    return size_of(type).and_then(std::bind_front(layout_of, buffer_bytes, columns)).and_then(std::bind_back(select_k, kept));
}
```

`MPSSizeofMPSDataType` derives an element size from the bit count `MPSDataType` encodes and answers 0 for sub-byte types, which `size_of` refuses. Columns arrive from a caller, so `ckd_mul` refuses a row size overflowing `std::size_t`, and MPSGraph's top-k requires `k` elements along the minor dimension, which `select_k` checks before a graph sees the request. `std::bind_front` and `std::bind_back` fix each step's other arguments, so the chain names its steps.

- `and_then` requires every step to return one error type, so a workflow fixes its error before composing, and a step from another package enters through `transform_error`
- Each step returns what later steps read (`Layout` holds `element_size`), and a step reading more than one earlier value nests in the first binder
- `value_or` evaluates its argument before the call, so a default costing work comes from `or_else`
- `and_then` on `std::expected<void, E>` takes a nullary callable, and `transform` with a callable returning `void` yields `std::expected<void, E>`
- Conditionals name `std::expected` on the value side, as a bare value and `std::unexpected` share no common type
- Values leave an outcome through `*` after a test, as `value()` reports a failure by throwing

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
#include <tuple>
#include <utility>
#include <vector>

enum class Refusal : std::uint8_t {
    Malformed,
    Range,
};

struct Fault {
    std::size_t index;
    Refusal refusal;
};

[[nodiscard]] auto parse_sample(std::string_view line) noexcept -> std::expected<float, Refusal> {
    float value{};
    const auto [end, code] = std::from_chars(line.data(), std::to_address(line.end()), value);
    return code == std::errc::result_out_of_range || (code == std::errc{} && !std::isfinite(value)) ? std::unexpected{Refusal::Range}
           : code != std::errc{} || end != std::to_address(line.end())                              ? std::unexpected{Refusal::Malformed}
                                                                                                    : std::expected<float, Refusal>{value};
}

[[nodiscard]] auto parse_samples(std::span<const std::string_view> lines) -> std::expected<std::vector<float>, std::vector<Fault>> {
    const auto parsed = lines | std::views::transform(parse_sample) | std::ranges::to<std::vector>();
    auto faults = std::views::zip(std::views::iota(std::size_t{0}), parsed) | std::views::filter([](const auto& entry) { return !std::get<1>(entry).has_value(); })
                  | std::views::transform([](const auto& entry) { return Fault{.index = std::get<0>(entry), .refusal = std::get<1>(entry).error()}; }) | std::ranges::to<std::vector>();
    return faults.empty() ? std::expected<std::vector<float>, std::vector<Fault>>{parsed | std::views::transform([](const auto& sample) { return *sample; }) | std::ranges::to<std::vector>()}
                          : std::unexpected{std::move(faults)};
}
```

One-component `.spi1d` LUTs hold one sample per line. `std::from_chars` allocates nothing and reads no locale, and it accepts `inf` and `nan`, which `parse_sample` refuses as `Range` beside magnitudes outside `float`. `parsed` holds each outcome once, so fault and value passes read stored results, and `std::views::zip` over `std::views::iota` numbers them, as Xcode's libc++ lacks `std::views::enumerate`.

- Callers keeping the elements that parsed take the vector of outcomes, and callers needing every element take `std::expected<std::vector<T>, std::vector<Fault>>`
- Positions name an element in its collection, and a caller holding a file's header offset turns an index into a line number

## [04]-[FOREIGN_FAILURES]

Dependencies report failure in their own form, and each form becomes an outcome at the call returning it:

| [INDEX] | [REPORT]                                        | [ENTRY]                                                         |
| :-----: | :---------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `std::error_code&` overload (`std::filesystem`) | Code kept as the fault's cause                                  |
|  [02]   | `errno` after a C call                          | `std::error_code{errno, std::generic_category()}` read next     |
|  [03]   | `nullptr`, `false`, or 0 (Rhino SDK)            | Refusal chosen at the call                                      |
|  [04]   | `nil` beside an `NSError**` (Apple frameworks)  | Refusal chosen at the call                                      |
|  [05]   | Thrown exception (`OCIO::Exception`)            | One function catching each type a caller responds to            |
|  [06]   | `NSException`                                   | Each precondition the header documents, checked before the call |

```cpp
#include <cstdint>
#include <expected>
#include <filesystem>
#include <system_error>

enum class Refusal : std::uint8_t {
    Unreadable,
};

struct Fault {
    Refusal refusal;
    std::filesystem::path subject;
    std::error_code cause;
};

[[nodiscard]] auto write_time(const std::filesystem::path& file) noexcept -> std::expected<std::filesystem::file_time_type, std::error_code> {
    std::error_code cause;
    const std::filesystem::file_time_type time = std::filesystem::last_write_time(file, cause);
    return cause ? std::unexpected{cause} : std::expected<std::filesystem::file_time_type, std::error_code>{time};
}

[[nodiscard]] auto is_stale(const std::filesystem::path& source, const std::filesystem::path& baked) -> std::expected<bool, Fault> {
    return write_time(source)
        .transform_error([&source](std::error_code cause) { return Fault{.refusal = Refusal::Unreadable, .subject = source, .cause = cause}; })
        .and_then([&baked](std::filesystem::file_time_type source_time) {
            return write_time(baked).transform([source_time](std::filesystem::file_time_type baked_time) { return baked_time < source_time; }).or_else([&baked](std::error_code cause) {
                return cause == std::errc::no_such_file_or_directory ? std::expected<bool, Fault>{true} : std::unexpected{Fault{.refusal = Refusal::Unreadable, .subject = baked, .cause = cause}};
            });
        });
}
```

`std::filesystem::last_write_time` reports through its `std::error_code&` overload and throws nothing. `transform_error` adds the subject a code lacks, `or_else` turns one foreign condition (no baked file yet) into a value, and every other code stays a `Fault` naming its file. `is_stale` nests one level, as its last step reads both times.

- Callers branching on a foreign condition compare the kept code against `std::errc` (`fault.cause == std::errc::permission_denied`), and no refusal restates it
- Throwing calls sit in one function whose `catch` maps each type a caller responds to (`OCIO::ExceptionMissingFile` to `Missing`), then the library's base type
- Cocoa signals programmer error with `NSException` and recovers from none, as Clang's ARC specification states, so `.mm` units catch none
- Rhino SDK calls returning `nullptr` (`CRhinoDoc::FromRuntimeSerialNumber`) become `Missing` at that call, as a later step reading a null pointer has lost which lookup failed

## [05]-[MESSAGES]

Text derives from typed values in one `std::formatter` specialization per refusal and fault, and a call site formats the value alone:

```cpp
#include <cstddef>
#include <cstdint>
#include <format>
#include <string_view>
#include <utility>

namespace rasm::imaging {

enum class Refusal : std::uint8_t {
    Malformed,
    Range,
};

[[nodiscard]] constexpr auto label(Refusal refusal) noexcept -> std::string_view {
    switch (refusal) {
    case Refusal::Malformed:
        return "malformed number";
    case Refusal::Range:
        return "outside the finite range";
    }
    std::unreachable();
}

struct Fault {
    std::size_t index;
    Refusal refusal;
};

}

template <>
struct std::formatter<rasm::imaging::Refusal> : std::formatter<std::string_view> {
    auto format(rasm::imaging::Refusal refusal, std::format_context& context) const -> std::format_context::iterator {
        return std::formatter<std::string_view>::format(rasm::imaging::label(refusal), context);
    }
};

template <>
struct std::formatter<rasm::imaging::Fault> {
    constexpr auto parse(std::format_parse_context& context) -> std::format_parse_context::iterator { return context.begin(); }

    auto format(const rasm::imaging::Fault& fault, std::format_context& context) const -> std::format_context::iterator {
        return std::format_to(context.out(), "sample {}: {}", fault.index, fault.refusal);
    }
};
```

- `label` spells each refusal's text once beside its enumeration, and `-Wswitch` names an enumerator without an arm
- Refusal formatters inherit `std::formatter<std::string_view>`, so width and fill apply to the label
- Fault formatters define `parse` to accept an empty spec alone, so `std::format`'s compile-time check refuses a spec its formatter ignores
- Fields print through their type's formatter, and a `std::error_code` cause prints through `message()`, as libc++ declares no formatter for it
- Packages whose failures cross a C face declare no formatter, as a status carries no text and the managed side writes each message

## [06]-[ENTRY_POINTS]

Entry points decode their input once, run their workflow, and translate its outcome to their caller's vocabulary in one place, as imperative code at a system boundary. Processes print each failure and return an exit status:

```cpp
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <format>
#include <print>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

namespace rasm::imaging {

enum class Refusal : std::uint8_t {
    Malformed,
    Range,
};

struct Fault {
    std::size_t index;
    Refusal refusal;
};

[[nodiscard]] auto parse_samples(std::span<const std::string_view> lines) -> std::expected<std::vector<float>, std::vector<Fault>>;

}

template <>
struct std::formatter<rasm::imaging::Fault> {
    constexpr auto parse(std::format_parse_context& context) -> std::format_parse_context::iterator { return context.begin(); }

    auto format(const rasm::imaging::Fault& fault, std::format_context& context) const -> std::format_context::iterator;
};

auto main(int count, char** values) -> int {
#pragma clang unsafe_buffer_usage begin
    const std::span arguments{values, static_cast<std::size_t>(count)};
#pragma clang unsafe_buffer_usage end
    const auto lines = arguments | std::views::drop(1) | std::views::transform([](const char* value) { return std::string_view{value}; }) | std::ranges::to<std::vector>();
    const auto parsed = rasm::imaging::parse_samples(lines);
    if (!parsed) {
        for (const rasm::imaging::Fault& fault : parsed.error()) {
            std::println(stderr, "{}", fault);
        }
        return EXIT_FAILURE;
    }
    std::println("{} samples", parsed->size());
    return EXIT_SUCCESS;
}
```

`argv` arrives as a pointer and a count, so one `unsafe_buffer_usage` region holds the `std::span` built from them. Failures print to `stderr` through `std::println`, and the status comes from `EXIT_SUCCESS` and `EXIT_FAILURE`.

C faces return a closed status enumeration, and each refusal enumerator takes the value of its status enumerator:

```cpp
#include <expected>
#include <type_traits>

extern "C" {

typedef enum __attribute__((enum_extensibility(closed))) RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;
}

namespace rasm::rhino {

enum class Refusal : std::underlying_type_t<RasmRhinoStatus> {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

[[nodiscard]] constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> RasmRhinoStatus { return result ? RasmRhinoStatusDone : static_cast<RasmRhinoStatus>(result.error()); }

template <typename Value>
[[nodiscard]] auto status_of(const std::expected<Value, Refusal>& result, Value* _Nonnull out) noexcept -> RasmRhinoStatus {
    if (!result) {
        return static_cast<RasmRhinoStatus>(result.error());
    }
    *out = *result;
    return RasmRhinoStatusDone;
}

}
```

- Conversion is one `static_cast`, and `Done` exists in the status alone, as no refusal means success
- Out parameters are written on success alone, so a refused call leaves the caller's storage as it was
- Values convert to their C aggregate through `transform` before `status_of`, and no text crosses, as the managed side adds a subject to the reason it maps each status to
