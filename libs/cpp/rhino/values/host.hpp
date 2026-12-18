#pragma once

#include <ankerl/unordered_dense.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdckdint.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <memory_resource>
#include <mutex>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <stdexcept>
#include <string_view>
#include <type_traits>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::values {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(Same_layout<rhino_uuid, ON_UUID> && offsetof(rhino_uuid, data2) == offsetof(ON_UUID, Data2) && offsetof(rhino_uuid, data3) == offsetof(ON_UUID, Data3)
              && offsetof(rhino_uuid, data4) == offsetof(ON_UUID, Data4));
static_assert(Same_layout<rhino_component_index, ON_COMPONENT_INDEX> && offsetof(rhino_component_index, index) == offsetof(ON_COMPONENT_INDEX, m_index));

// --- [MODELS] --------------------------------------------------------------------------

class Object_cursor {
public:
    using difference_type = std::ptrdiff_t;
    using value_type = CRhinoObject;

    explicit Object_cursor(CRhinoObjectIterator& source [[clang::lifetimebound]])
        : source_{source}, current_{source.First()} {}

    auto operator*() const noexcept -> const CRhinoObject& { return *current_; }

    auto operator++() -> Object_cursor& {
        current_ = source_.get().Next();
        return *this;
    }

    auto operator++(int) -> void { ++*this; }

    friend auto operator==(const Object_cursor& cursor, std::default_sentinel_t) noexcept -> bool { return cursor.current_ == nullptr; }

private:
    std::reference_wrapper<CRhinoObjectIterator> source_;
    const CRhinoObject* _Nullable current_;
};

// --- [TEXT]

inline constexpr unsigned int text_unrecoverable_errors = 1U | 2U;

inline auto text_error_policy() noexcept -> const ON_UnicodeErrorParameters& { return ON_UnicodeErrorParameters::MaskErrors; }

inline auto view_of(const ON_wString& text [[clang::lifetimebound]]) -> std::wstring_view { return std::wstring_view{text.Array(), text.UnsignedLength()}; }

template <typename Unit>
inline auto safe_text_chunk(std::span<const Unit> remaining, std::size_t limit) noexcept -> std::size_t {
    const auto bound = std::min(remaining.size(), limit);
    return bound == limit && remaining.size() > limit
           && ON_IsValidUTF16SurrogatePair(static_cast<unsigned int>(std::bit_cast<std::make_unsigned_t<Unit>>(remaining[bound - 1U])),
               static_cast<unsigned int>(std::bit_cast<std::make_unsigned_t<Unit>>(remaining[bound])))
        ? bound - 1U
        : bound;
}

template <typename Unit, std::invocable<std::span<const Unit>> Step>
inline auto each_text_chunk(std::span<const Unit> input, std::size_t limit, Step step) -> std::expected<void, Rhino_error> {
    std::expected<void, Rhino_error> outcome{};
    for (auto remaining = input; outcome && !remaining.empty();) {
        const auto length = safe_text_chunk(remaining, limit);
        outcome = std::invoke(step, remaining.first(length));
        remaining = remaining.subspan(length);
    }
    return outcome;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Text_rows {
public:
    auto try_units(std::wstring_view text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
        static_assert(sizeof(wchar_t) == sizeof(ON__UINT32));
        static_assert(std::same_as<ON__UINT16, std::uint16_t>);
        static constexpr ON__UINT16 empty_unit{};
        constexpr std::size_t chunk_capacity = 4096UZ;
        constexpr std::size_t max_units = static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(ON__UINT16);
        const auto& [_, mask, replacement] = text_error_policy();
        std::array<ON__UINT32, chunk_capacity> scalars{};
        const auto load_scalars = [&scalars](std::span<const wchar_t> chunk) noexcept {
            std::ranges::transform(chunk, scalars.begin(), [](wchar_t value) static noexcept { return std::bit_cast<ON__UINT32>(value); });
            return std::span<const ON__UINT32>{scalars.data(), chunk.size()};
        };
        std::size_t total{};
        const auto measure = [&](std::span<const wchar_t> chunk) -> std::expected<void, Rhino_error> {
            const auto loaded = load_scalars(chunk);
            unsigned int status{};
            const ON__UINT32* next{};
            const int needed = ON_ConvertUTF32ToUTF16(0, loaded.data(), static_cast<int>(loaded.size()), nullptr, 0, &status, mask, replacement, &next);
            return require((status & text_unrecoverable_errors) == 0U && needed >= 0 && next == loaded.data() + loaded.size(), Rhino_error::invalid)
                .and_then([&] { return filled(std::size_t{}, Rhino_error::out_of_range, [&](std::size_t& sum) { return !ckd_add(&sum, total, static_cast<std::size_t>(needed)) && sum <= max_units; }); })
                .transform([&total](std::size_t sum) { total = sum; });
        };
        const auto allocate_and_encode = [&] -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
            const auto buffer = std::span{std::pmr::polymorphic_allocator<>{&units_}.allocate_object<ON__UINT16>(total), total};
            std::size_t written{};
            const auto encode = [&](std::span<const wchar_t> chunk) -> std::expected<void, Rhino_error> {
                const auto loaded = load_scalars(chunk);
                const auto remaining = buffer.size() - written;
                const auto capacity = static_cast<int>(std::min<std::size_t>(remaining, static_cast<std::size_t>(std::numeric_limits<int>::max())));
                unsigned int status{};
                const ON__UINT32* next{};
                const int produced = ON_ConvertUTF32ToUTF16(0, loaded.data(), static_cast<int>(loaded.size()), buffer.subspan(written).data(), capacity, &status, mask, replacement, &next);
                return require(
                    (status & text_unrecoverable_errors) == 0U && produced >= 0 && static_cast<std::size_t>(produced) <= remaining && next == loaded.data() + loaded.size(), Rhino_error::invalid)
                    .transform([&written, produced] { written += static_cast<std::size_t>(produced); });
            };
            return each_text_chunk(std::span{text}, chunk_capacity, encode)
                .and_then([&] { return require(written == total, Rhino_error::failed); })
                .transform([buffer, written] -> std::span<const std::uint16_t> { return buffer.first(written); });
        };
        return text.empty() ? std::expected<std::span<const std::uint16_t>, Rhino_error>{std::span<const std::uint16_t>{&empty_unit, 0UZ}}
                            : each_text_chunk(std::span{text}, chunk_capacity, measure)
                                  .and_then([&] { return total == 0U ? std::expected<std::span<const std::uint16_t>, Rhino_error>{std::span<const std::uint16_t>{&empty_unit, 0UZ}} : allocate_and_encode(); });
    }

    auto try_units(const ON_wString& text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> { return try_units(view_of(text)); }

    auto try_view(const auto& text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
        return try_units(text).transform([](std::span<const std::uint16_t> held) static noexcept { return rhino_text{.units = held.data(), .count = held.size()}; });
    }

    auto units(std::wstring_view text) [[clang::lifetimebound]] -> std::span<const std::uint16_t> {
        const auto converted = try_units(text);
        return converted ? *converted : converted.error() == Rhino_error::out_of_memory ? throw std::bad_alloc{} : throw std::length_error{"text conversion out of range"};
    }

    auto units(const ON_wString& text) [[clang::lifetimebound]] -> std::span<const std::uint16_t> { return units(view_of(text)); }

    auto view(const auto& text) [[clang::lifetimebound]] -> rhino_text {
        const auto held = units(text);
        return {.units = held.data(), .count = held.size()};
    }

private:
    std::pmr::monotonic_buffer_resource units_{};
};

template <typename Value>
class Process_slots {
public:
    static auto slot_for(const ON_UUID& id) -> std::shared_ptr<Value> {
        [[clang::no_destroy]] static Registry registry;
        const std::scoped_lock lock{registry.guard};
        auto& held = registry.entries[id];
        return held == nullptr ? held = std::make_shared<Value>() : held;
    }

private:
    struct Registry {
        std::mutex guard{};
        ankerl::unordered_dense::map<ON_UUID, std::shared_ptr<Value>, ON_UuidHasher> entries{};
    };
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [THREADS]

inline auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

inline auto require_main_thread() noexcept -> std::expected<void, Rhino_error> { return require(on_main_thread(), Rhino_error::declined); }

template <typename Owned>
struct Release_on_main_thread {
    static auto operator()(Owned* _Nullable owned) noexcept -> void {
        constexpr auto destroy = [](void* _Nullable address) static noexcept { contain([address] { const std::unique_ptr<Owned> adopted{static_cast<Owned*>(address)}; }); };
        owned == nullptr || on_main_thread() ? destroy(owned) : dispatch_async_f(dispatch_get_main_queue(), owned, destroy);
    }
};

// --- [LOOKUPS]

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Rhino_error> { return present(CRhinoDoc::FromRuntimeSerialNumber(serial), Rhino_error::missing); }

inline auto view_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoView>, Rhino_error> { return present(CRhinoView::FromRuntimeSerialNumber(serial), Rhino_error::missing); }

inline auto display_attributes_of(const rhino_uuid& mode) -> std::expected<std::reference_wrapper<const CDisplayPipelineAttributes>, Rhino_error> {
    return present(CRhinoDisplayAttrsMgr::FindDisplayAttrs(std::bit_cast<ON_UUID>(mode)), Rhino_error::missing);
}

inline auto object_of(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Rhino_error> {
    return present(object.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id)), Rhino_error::missing);
}

inline auto identity_of(const CRhinoObject& object) -> rhino_object { return {.document = object.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rhino_uuid>(object.ModelObjectId())}; }

inline auto objects_in(CRhinoObjectIterator& source [[clang::lifetimebound]]) -> std::ranges::subrange<Object_cursor, std::default_sentinel_t> {
    return {Object_cursor{source}, std::default_sentinel};
}

template <auto Count, typename Table, typename Row = std::remove_cvref_t<decltype(std::declval<const Table&>()[0])>>
    requires std::is_invocable_r_v<int, decltype(Count), const Table&> && requires(const Row& row) {
        { row.IsDeleted() } -> std::convertible_to<bool>;
    }
auto live_rows(const Table& table [[clang::lifetimebound]]) {
    return std::views::indices(std::invoke(Count, table))
           | std::views::transform([&table](int index) -> const Row& { return table[index]; })
           | std::views::filter([](const Row& row) static { return !row.IsDeleted(); });
}

inline constexpr auto uuid_less = [](const ON_UUID& left, const ON_UUID& right) static noexcept { return ON_UuidCompare(left, right) < 0; };

// --- [COMPONENTS]

inline auto reference_of(const rhino_object_component& stated) -> std::expected<std::optional<CRhinoObjRef>, Rhino_error> {
    return decode_optional(ON_UuidIsNil(std::bit_cast<ON_UUID>(stated.object.id)) ? std::nullopt : std::optional<const rhino_object_component&>{stated}, [](const rhino_object_component& held) static {
        return object_of(held.object).transform([&held](const CRhinoObject& object) {
            CRhinoObjRef reference{&object};
            reference.SetSelectionComponent(ON_COMPONENT_INDEX{ON_COMPONENT_INDEX::Type(held.component.type), held.component.index});
            return reference;
        });
    });
}

inline auto component_of(const CRhinoObjRef& reference) -> rhino_object_component {
    return {
        .object = {.document = reference.DocumentRuntimeSerialNumber(), .id = std::bit_cast<rhino_uuid>(reference.ObjectUuid())},
        .component = std::bit_cast<rhino_component_index>(reference.GeometryComponentIndex())
    };
}

// --- [TEXT]

inline auto wide_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    const auto decode = [](std::span<const std::uint16_t> units) static -> std::expected<ON_wString, Rhino_error> {
        static_assert(std::same_as<ON__UINT16, std::uint16_t>);
        constexpr std::size_t chunk_limit = static_cast<std::size_t>(std::numeric_limits<int>::max());
        constexpr std::size_t max_wide =
            std::min<std::size_t>(static_cast<std::size_t>(ON_wString::MaximumStringLength), static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(wchar_t));
        const auto& [_, mask, replacement] = text_error_policy();
        std::size_t total{};
        const auto measure = [&](std::span<const std::uint16_t> chunk) -> std::expected<void, Rhino_error> {
            unsigned int status{};
            const ON__UINT16* next{};
            const int needed = ON_ConvertUTF16ToWideChar(0, chunk.data(), static_cast<int>(chunk.size()), nullptr, 0, &status, mask, replacement, &next);
            return require((status & text_unrecoverable_errors) == 0U && needed >= 0 && next == chunk.data() + chunk.size(), Rhino_error::invalid)
                .and_then([&] { return filled(std::size_t{}, Rhino_error::out_of_range, [&](std::size_t& sum) { return !ckd_add(&sum, total, static_cast<std::size_t>(needed)) && sum <= max_wide; }); })
                .transform([&total](std::size_t sum) { total = sum; });
        };
        const auto populate = [&] -> std::expected<ON_wString, Rhino_error> {
            ON_wString wide;
            return present(wide.ReserveArray(total), Rhino_error::out_of_memory).and_then([&](wchar_t& first) {
                std::size_t written{};
                const auto buffer = std::span{&first, total};
                const auto convert = [&](std::span<const std::uint16_t> chunk) -> std::expected<void, Rhino_error> {
                    const auto remaining = buffer.size() - written;
                    const auto capacity = static_cast<int>(std::min<std::size_t>(remaining, chunk_limit));
                    unsigned int status{};
                    const ON__UINT16* next{};
                    const int produced = ON_ConvertUTF16ToWideChar(0, chunk.data(), static_cast<int>(chunk.size()), buffer.subspan(written).data(), capacity, &status, mask, replacement, &next);
                    return require(
                        (status & text_unrecoverable_errors) == 0U && produced >= 0 && static_cast<std::size_t>(produced) <= remaining && next == chunk.data() + chunk.size(), Rhino_error::invalid)
                        .transform([&written, produced] { written += static_cast<std::size_t>(produced); });
                };
                return each_text_chunk(units, chunk_limit, convert)
                    .and_then([&] { return require(written == total && wide.SetLength(written) != nullptr, Rhino_error::failed); })
                    .transform([&wide] { return std::move(wide); });
            });
        };
        return units.empty() ? std::expected<ON_wString, Rhino_error>{}
                             : each_text_chunk(units, chunk_limit, measure).and_then([&] { return total == 0U ? std::expected<ON_wString, Rhino_error>{} : populate(); });
    };
    return elements_of(text.units, text.count).and_then(decode);
}

inline auto terminated_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return wide_text(text).and_then(
        [](ON_wString decoded) static { return filled(std::move(decoded), Rhino_error::invalid, [](const ON_wString& value) static { return !view_of(value).contains(L'\0'); }); });
}

// --- [COLORS]

inline auto color_of(rhino_color color) -> ON_Color { return ON_Color{std::rotr(std::byteswap(color.argb ^ 0xFF000000U), 8)}; }

inline auto argb_of(const ON_Color& color) -> std::uint32_t { return std::byteswap(std::rotl(static_cast<unsigned int>(color), 8)) ^ 0xFF000000U; }

// --- [PIXELS]

static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA32F) == rhino_pixel_format_rgba32f);
static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA16F) == rhino_pixel_format_rgba16f);
static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA8) == rhino_pixel_format_rgba8);
static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8) == rhino_pixel_format_bgra8);

auto writable_dib_pixels(CRhinoDib& dib [[clang::lifetimebound]]) -> std::expected<rhino_pixels, Rhino_error>;

struct Dib_pixels {
    rhino_pixels pixels;
    std::unique_ptr<std::byte[]> converted;
};

auto dib_pixels_of(CRhinoDib& dib [[clang::lifetimebound]], std::optional<rhino_pixel_format> layout) -> std::expected<Dib_pixels, Rhino_error>;

auto read_dib_pixels(CRhinoDib& dib, std::invocable<const rhino_pixels&> auto read, std::optional<rhino_pixel_format> layout = std::nullopt) -> std::expected<void, Rhino_error> {
    return dib_pixels_of(dib, layout).and_then([&read](const Dib_pixels& view) { return std::invoke(read, view.pixels); });
}

inline auto rows_of(const rhino_pixels& pixels) {
    return require(pixels.data != nullptr && pixels.pixel_size != 0U && pixels.region.width >= 0 && pixels.region.height >= 0
                       && pixels.stride / pixels.pixel_size >= static_cast<std::size_t>(pixels.region.width),
        Rhino_error::invalid)
        .and_then([&pixels] { return require(pixels.region.height == 0 || pixels.stride <= pixels.length / static_cast<std::size_t>(pixels.region.height), Rhino_error::out_of_range); })
        .and_then([&pixels] { return elements_of(static_cast<std::byte*>(pixels.data), pixels.length); })
        .transform([pixels](std::span<std::byte> bytes) {
            return std::views::indices(static_cast<std::size_t>(pixels.region.height)) | std::views::transform([bytes, pixels](std::size_t index) {
                return bytes.subspan(
                    (pixels.bottom_up ? static_cast<std::size_t>(pixels.region.height) - 1U - index : index) * pixels.stride, static_cast<std::size_t>(pixels.region.width) * pixels.pixel_size);
            });
        });
}

}
