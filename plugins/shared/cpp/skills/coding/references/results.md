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
#include <utility>
#include <vector>

namespace imaging {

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

constexpr auto check_size(const CubeHeader& header) noexcept -> std::expected<void, Refusal> {
    return header.size >= 2 && header.size <= 256 ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Range};
}

constexpr auto check_domain(const CubeHeader& header) noexcept -> std::expected<void, Refusal> {
    const Rgb& low = header.domain_min;
    const Rgb& high = header.domain_max;
    return low.red < high.red && low.green < high.green && low.blue < high.blue ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Degenerate};
}

constexpr auto check_count(const CubeHeader& header, std::size_t samples) noexcept -> std::expected<void, Refusal> {
    return std::size_t{header.size} * header.size * header.size == samples ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Miscounted};
}

constexpr auto validate(const CubeHeader& header, std::size_t samples) -> std::expected<void, std::vector<Refusal>> {
    const std::array checks{check_size(header).and_then([&] { return check_count(header, samples); }), check_domain(header)};
    auto refusals = checks | std::views::filter([](const auto& check) { return !check; }) | std::views::transform([](const auto& check) { return check.error(); }) | std::ranges::to<std::vector>();
    return refusals.empty() ? std::expected<void, std::vector<Refusal>>{} : std::unexpected{std::move(refusals)};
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

```cpp rhino
#include <cstdint>
#include <expected>
#include <functional>

namespace native {

enum class Refusal : std::uint8_t {
    Missing,
    Mismatched,
    Invalid,
};

inline auto object_of(unsigned int document, const ON_UUID& id) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    const CRhinoObject* const object = CRhinoObject::FromId(document, id);
    return object != nullptr ? std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>{*object} : std::unexpected{Refusal::Missing};
}

inline auto mesh_of(const CRhinoObject& object) -> std::expected<std::reference_wrapper<const ON_Mesh>, Refusal> {
    const ON_Mesh* const mesh = ON_Mesh::Cast(object.Geometry());
    return mesh != nullptr ? std::expected<std::reference_wrapper<const ON_Mesh>, Refusal>{*mesh} : std::unexpected{Refusal::Mismatched};
}

inline auto solid_of(const ON_Mesh& mesh) -> std::expected<std::reference_wrapper<const ON_Mesh>, Refusal> {
    return mesh.IsSolid() ? std::expected<std::reference_wrapper<const ON_Mesh>, Refusal>{mesh} : std::unexpected{Refusal::Invalid};
}

inline auto solid_volume(unsigned int document, const ON_UUID& id) -> std::expected<double, Refusal> {
    return object_of(document, id).and_then(mesh_of).and_then(solid_of).transform([](const ON_Mesh& mesh) { return mesh.Volume(mesh.BoundingBox().Center()); });
}

}
```

`CRhinoObject::FromId` answers null for an id its document lacks or deleted, `ON_Mesh::Cast` answers null for geometry of another class, and `ON_Mesh::IsSolid` answers false for a mesh other than a closed oriented manifold, so each step names the refusal its call implies and hands its successor a narrower borrow. `transform` measures volume about its mesh's bounding box center, which `opennurbs_mesh.h` recommends as base point for a solid one mesh encloses.

- `and_then` refuses a step returning another error type at compile time, so a workflow fixes its error before composing
- Steps from another package enter through `transform_error`, which maps their error onto the workflow's
- Borrows inside an outcome are `std::reference_wrapper<T>`, as `std::expected` refuses a reference, and steps keep their `const T&` parameter
- Steps reading more than one earlier value nest inside the binder of the first
- `value_or` evaluates its argument before the call, so a default costing work comes from `or_else`
- `and_then` on `std::expected<void, E>` takes a nullary callable, and `transform` with a callable returning `void` yields `std::expected<void, E>`
- Conditionals name `std::expected` on the value side, as a bare value and `std::unexpected` share no common type

## [03]-[ACCUMULATION]

Elements of a collection each produce an outcome, and the collection returns every value or every failure with its position:

```cpp
#include <algorithm>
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

enum class Refusal : std::uint8_t {
    Malformed,
    Range,
};

struct Fault {
    std::size_t index;
    Refusal refusal;
};

struct Partition {
    std::vector<float> values;
    std::vector<Fault> faults;
};

inline auto parse_sample(std::string_view line) noexcept -> std::expected<float, Refusal> {
    float value{};
    const auto [end, code] = std::from_chars(std::to_address(line.begin()), std::to_address(line.end()), value);
    return code == std::errc::result_out_of_range || (code == std::errc{} && !std::isfinite(value)) ? std::unexpected{Refusal::Range}
           : code != std::errc{} || end != std::to_address(line.end())                              ? std::unexpected{Refusal::Malformed}
                                                                                                    : std::expected<float, Refusal>{value};
}

inline auto parse_samples(std::span<const std::string_view> lines) -> std::expected<std::vector<float>, std::vector<Fault>> {
    auto [values, faults] = std::ranges::fold_left(std::views::zip(std::views::indices(lines.size()), lines), Partition{}, [](Partition partition, const auto& entry) {
        const auto& [index, line] = entry;
        const auto sample = parse_sample(line);
        if (sample) {
            partition.values.push_back(*sample);
        } else {
            partition.faults.push_back(Fault{.index = index, .refusal = sample.error()});
        }
        return partition;
    });
    return faults.empty() ? std::expected<std::vector<float>, std::vector<Fault>>{std::move(values)} : std::unexpected{std::move(faults)};
}

}
```

One-component `.spi1d` LUTs hold one sample per line. `std::from_chars` allocates nothing and reads no locale, and it accepts `inf` and `nan`, which `parse_sample` refuses as `Range` beside magnitudes outside `float`. Each `fold_left` step parses one line and sorts its outcome into the `Partition`, so no container of outcomes exists.

Xcode's libc++ refuses a container or view of a non-void `std::expected` under C++26: its `operator==(const expected&, const T2&)` takes the outcome without deducing it, so `==` or `!=` between iterators whose type names `std::expected<T, E>` (`ranges::to` building a `std::vector`, `zip` or `transform` over one) checks a constraint that depends on itself. LLVM 23's libc++ deduces that parameter (LLVM issue 160431), and `std::expected<void, E>` declares no such operator, so the array of rule outcomes `validate` holds builds under both.

- Shared packages hold no non-void `std::expected` in a container or view until Xcode's libc++ deduces that parameter, and a fold sorts each outcome as it arrives
- Callers continuing past faulty elements read both vectors of the partition, and callers needing every element take `std::expected<std::vector<T>, std::vector<Fault>>`
- Positions name an element in its collection, and a caller holding a file's header offset turns an index into a line number

## [04]-[FOREIGN_FAILURES]

Dependencies report failure in their own form, and each form becomes an outcome at the call returning it:

| [INDEX] | [REPORT]                                        | [ENTRY]                                                         |
| :-----: | :---------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `std::error_code&` overload (`std::filesystem`) | Code kept as the fault's cause                                  |
|  [02]   | `errno` after a C call                          | `std::error_code{errno, std::generic_category()}` read next     |
|  [03]   | `nullptr`, `false`, or 0 (Rhino SDK)            | Refusal chosen at the call                                      |
|  [04]   | `nil` or `NO` beside an `NSError**` (Cocoa)     | Refusal chosen from the return, `NSError` read after it alone   |
|  [05]   | Exception from a call no other overload serves  | One function catching each type a caller responds to            |
|  [06]   | `NSException`                                   | Each precondition the header documents, checked before the call |

```cpp
#include <cstdint>
#include <expected>
#include <filesystem>
#include <system_error>

namespace imaging {

enum class Refusal : std::uint8_t {
    Unreadable,
};

struct Fault {
    Refusal refusal;
    std::filesystem::path subject;
    std::error_code cause;
};

inline auto write_time(const std::filesystem::path& file) noexcept -> std::expected<std::filesystem::file_time_type, std::error_code> {
    std::error_code cause;
    const std::filesystem::file_time_type time = std::filesystem::last_write_time(file, cause);
    return cause ? std::unexpected{cause} : std::expected<std::filesystem::file_time_type, std::error_code>{time};
}

inline auto is_stale(const std::filesystem::path& source, const std::filesystem::path& baked) -> std::expected<bool, Fault> {
    return write_time(source)
        .transform_error([&source](std::error_code cause) { return Fault{.refusal = Refusal::Unreadable, .subject = source, .cause = cause}; })
        .and_then([&baked](std::filesystem::file_time_type source_time) {
            return write_time(baked).transform([source_time](std::filesystem::file_time_type baked_time) { return baked_time < source_time; }).or_else([&baked](std::error_code cause) {
                return cause == std::errc::no_such_file_or_directory ? std::expected<bool, Fault>{true} : std::unexpected{Fault{.refusal = Refusal::Unreadable, .subject = baked, .cause = cause}};
            });
        });
}

}
```

`std::filesystem::last_write_time` reports through its `std::error_code&` overload and throws nothing. `transform_error` adds the subject a code lacks, `or_else` turns one foreign condition (no baked file yet) into a value, and every other code stays a `Fault` naming its file. `is_stale` nests one level, as its last step reads both times.

- Callers branching on a foreign condition compare the kept code against `std::errc` (`fault.cause == std::errc::permission_denied`), and no refusal restates it
- Cocoa states success through the return alone, and its `NSError` holds a domain and code a caller tests, never its message text
- Throwing calls sit in one function whose `catch` clauses map each exception type a caller responds to onto a refusal, the dependency's base type last
- Cocoa signals programmer error with `NSException` and recovers from none, as Clang's ARC specification states, so `.mm` units catch none
- Rhino SDK lookups returning `nullptr` (`CRhinoObject::FromId`) become `Missing` at their call, as a later step reading a null pointer has lost which lookup failed

## [05]-[MESSAGES]

Text derives from typed values in one `std::formatter` specialization per refusal and fault, and a call site formats the value alone:

```cpp
#include <cstddef>
#include <cstdint>
#include <format>
#include <string_view>
#include <utility>

namespace imaging {

enum class Refusal : std::uint8_t {
    Malformed,
    Range,
};

constexpr auto label(Refusal refusal) noexcept -> std::string_view {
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
struct std::formatter<imaging::Refusal> : std::formatter<std::string_view> {
    auto format(imaging::Refusal refusal, std::format_context& context) const -> std::format_context::iterator { return std::formatter<std::string_view>::format(imaging::label(refusal), context); }
};

template <>
struct std::formatter<imaging::Fault> {
    static constexpr auto parse(std::format_parse_context& context) -> std::format_parse_context::iterator { return context.begin(); }

    static auto format(const imaging::Fault& fault, std::format_context& context) -> std::format_context::iterator {
        return std::format_to(context.out(), "sample {}: {}", fault.index, fault.refusal);
    }
};
```

- `label` spells each refusal's text once beside its enumeration, and `-Wswitch` names an enumerator without an arm
- Refusal formatters inherit `std::formatter<std::string_view>`, so width and fill apply to the label
- Fault formatters define `parse` to accept an empty spec alone, so `std::format`'s compile-time check refuses a spec its formatter ignores
- Fields print through their type's formatter, `std::error_code` through `message()` and `std::filesystem::path` through `string()`, as libc++ formats neither
- Packages whose failures cross a C face declare no formatter, as a status carries no text and the managed side writes each message

## [06]-[ENTRY_POINTS]

Entry points decode their input once, run their workflow, and translate its outcome to their caller's vocabulary in one place, as imperative code at a system boundary. Processes print each failure and return an exit status:

```cpp
#include <algorithm>
#include <charconv>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <expected>
#include <format>
#include <memory>
#include <print>
#include <ranges>
#include <span>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

namespace imaging {

namespace {

enum class Refusal : std::uint8_t {
    Malformed,
    Range,
};

struct Fault {
    std::size_t index;
    Refusal refusal;
};

struct Partition {
    std::vector<float> values;
    std::vector<Fault> faults;
};

constexpr auto label(Refusal refusal) noexcept -> std::string_view {
    switch (refusal) {
    case Refusal::Malformed:
        return "malformed number";
    case Refusal::Range:
        return "outside the finite range";
    }
    std::unreachable();
}

auto parse_sample(std::string_view line) noexcept -> std::expected<float, Refusal> {
    float value{};
    const auto [end, code] = std::from_chars(std::to_address(line.begin()), std::to_address(line.end()), value);
    return code == std::errc::result_out_of_range || (code == std::errc{} && !std::isfinite(value)) ? std::unexpected{Refusal::Range}
           : code != std::errc{} || end != std::to_address(line.end())                              ? std::unexpected{Refusal::Malformed}
                                                                                                    : std::expected<float, Refusal>{value};
}

auto parse_samples(std::span<const std::string_view> lines) -> std::expected<std::vector<float>, std::vector<Fault>> {
    auto [values, faults] = std::ranges::fold_left(std::views::zip(std::views::indices(lines.size()), lines), Partition{}, [](Partition partition, const auto& entry) {
        const auto& [index, line] = entry;
        const auto sample = parse_sample(line);
        if (sample) {
            partition.values.push_back(*sample);
        } else {
            partition.faults.push_back(Fault{.index = index, .refusal = sample.error()});
        }
        return partition;
    });
    return faults.empty() ? std::expected<std::vector<float>, std::vector<Fault>>{std::move(values)} : std::unexpected{std::move(faults)};
}

}

}

template <>
struct std::formatter<imaging::Refusal> : std::formatter<std::string_view> {
    auto format(imaging::Refusal refusal, std::format_context& context) const -> std::format_context::iterator { return std::formatter<std::string_view>::format(imaging::label(refusal), context); }
};

template <>
struct std::formatter<imaging::Fault> {
    static constexpr auto parse(std::format_parse_context& context) -> std::format_parse_context::iterator { return context.begin(); }

    static auto format(const imaging::Fault& fault, std::format_context& context) -> std::format_context::iterator {
        return std::format_to(context.out(), "sample {}: {}", fault.index, fault.refusal);
    }
};

auto main(int count, char** values) -> int try {
#pragma clang unsafe_buffer_usage begin
    const std::span arguments{values, static_cast<std::size_t>(count)};
#pragma clang unsafe_buffer_usage end
    const auto lines = arguments | std::views::drop(1) | std::views::transform([](const char* value) { return std::string_view{value}; }) | std::ranges::to<std::vector>();
    const auto parsed = imaging::parse_samples(lines);
    if (!parsed) {
        for (const imaging::Fault& fault : parsed.error()) {
            std::println(stderr, "{}", fault);
        }
        return EXIT_FAILURE;
    }
    std::println("{} samples", parsed->size());
    return EXIT_SUCCESS;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`argv` arrives as a pointer and a count, so one `unsafe_buffer_usage` region holds the `std::span` built from them. Failures print to `stderr` through `std::println`, and the status comes from `EXIT_SUCCESS` and `EXIT_FAILURE`. Standard members `main` reaches throw (`std::ranges::to` or a sized `std::vector` allocating, `std::println` on a short write, a thread pool's constructor), and an exception leaving `main` calls `std::terminate`, so every `main` is a function `try` block catching `std::exception` and returning `EXIT_FAILURE`.

- Entry points test an outcome once and read its value through `*` or `->` after that test, where a step inside a workflow binds
- Processes define their workflow, refusal, and fault in an anonymous namespace, which `std::formatter` specializations name through `imaging`

C face entries return their workflow's outcome through `status_of`, and `Refusal` gives each enumerator the value of its status enumerator:

```cpp rhino
#include <bit>
#include <cstdint>
#include <expected>
#include <optional>
#include <type_traits>

extern "C" {

typedef struct NativeUuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} NativeUuid;

typedef enum NativeStatus {
    NativeStatusDone,
    NativeStatusDeclined,
    NativeStatusMissing,
    NativeStatusInvalid,
    NativeStatusOutside,
    NativeStatusMismatched,
    NativeStatusUnsupported,
} NativeStatus;

__attribute__((nothrow)) NativeStatus native_render_session_document_read(NativeUuid render_session, uint32_t* _Nonnull document);
}

namespace native {

namespace {

enum class Refusal : std::uint8_t {
    Declined = NativeStatusDeclined,
    Missing = NativeStatusMissing,
    Invalid = NativeStatusInvalid,
    Outside = NativeStatusOutside,
    Mismatched = NativeStatusMismatched,
    Unsupported = NativeStatusUnsupported,
};

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> NativeStatus { return result ? NativeStatusDone : static_cast<NativeStatus>(result.error()); }

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto status_of(const std::expected<Value, Refusal>& result, Value& out) noexcept -> NativeStatus {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

auto render_session_document(const ON_UUID& render_session) -> std::expected<std::uint32_t, Refusal> {
    const IRhRdkRenderSession* const found = ::RhRdkFindRenderSession(render_session);
    const std::optional<unsigned int> document = found == nullptr ? std::nullopt : std::optional{found->RhinoDocSerialNumber()};
    return document && *document != CRhinoDoc::NullRuntimeSerialNumber ? std::expected<std::uint32_t, Refusal>{*document} : std::unexpected{Refusal::Missing};
}

}

extern "C" NativeStatus native_render_session_document_read(NativeUuid render_session, uint32_t* _Nonnull document) noexcept {
    return status_of(render_session_document(std::bit_cast<ON_UUID>(render_session)), *document);
}

}
```

`RhRdkFindRenderSession` answers null for an id no render session holds, and `RhRdkPlugIn.h` has callers keep the id in place of its pointer, so `render_session_document` reads the document serial at the call and refuses `Missing` for a missing session or `CRhinoDoc::NullRuntimeSerialNumber`, which `rhinoSdkDoc.h` states names no document. The entry writes that serial through `status_of`, which lowers each outcome shape onto the status:
- Conversion is one `static_cast`, and `Done` exists in the status alone, as no refusal means success
- Out parameters are references an entry binds through its `_Nonnull` pointer, written on success alone, so a refusal leaves that storage as it was
- Owned results take the overload releasing their `std::unique_ptr` into the out parameter, so the caller owns the object from `Done` on
- Values convert to their C aggregate through `transform` before `status_of`, and no text crosses, as the managed side adds a subject to the reason it maps each status to
- Use `references/c-abi.md` for the face these entries export
