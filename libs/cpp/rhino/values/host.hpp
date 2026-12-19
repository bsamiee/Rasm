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
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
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

inline auto view_of(const ON_wString& text [[clang::lifetimebound]]) -> std::wstring_view { return std::wstring_view{text.Array(), text.UnsignedLength()}; }

template <auto Convert, typename To, typename From, typename Allocate>
auto transcode_text(std::span<const From> input, std::size_t max_output, Allocate allocate) {
    constexpr std::size_t expansion = std::max(sizeof(From), sizeof(To)) / sizeof(To);
    constexpr std::size_t stride = static_cast<std::size_t>(std::numeric_limits<int>::max()) / expansion - 1UZ;
    const auto boundary = [input](std::size_t index) {
        const auto at = std::min(input.size(), index * stride);
        return at > 0UZ && at < input.size() && ON_IsValidUTF16SurrogatePair(input[at - 1UZ], input[at]) ? at - 1UZ : at;
    };
    const auto chunks = std::views::indices(input.size() / stride + (input.size() % stride != 0UZ)) | std::views::transform([input, boundary](std::size_t index) {
        const auto start = boundary(index);
        return input.subspan(start, boundary(index + 1UZ) - start);
    });
    const auto fold = [&chunks](auto step) {
        return std::ranges::fold_left(
            chunks, std::expected<std::size_t, Rhino_error>{0UZ}, [&step](auto count, auto chunk) { return count.and_then([&](std::size_t offset) { return std::invoke(step, offset, chunk); }); });
    };
    const auto& [_, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
    const auto convert_chunk = [mask, replacement](std::span<const From> chunk, std::span<To> target) -> std::expected<std::size_t, Rhino_error> {
        const auto capacity = static_cast<int>(std::min<std::size_t>(target.size(), static_cast<std::size_t>(std::numeric_limits<int>::max())));
        unsigned int status{};
        const From* next{};
        const int produced = std::invoke(Convert, 0, chunk.data(), static_cast<int>(chunk.size()), target.empty() ? nullptr : target.data(), capacity, &status, mask, replacement, &next);
        return require((status & text_unrecoverable_errors) == 0U && produced >= 0 && (target.empty() || static_cast<std::size_t>(produced) <= target.size()) && next == std::to_address(chunk.end()),
            Rhino_error::invalid)
            .transform([produced] { return static_cast<std::size_t>(produced); });
    };
    const auto measure = [&](std::size_t total, std::span<const From> chunk) {
        return convert_chunk(chunk, std::span<To>{}).and_then([total, max_output](std::size_t needed) {
            return filled(std::size_t{}, Rhino_error::out_of_range, [total, needed, max_output](std::size_t& sum) { return !ckd_add(&sum, total, needed) && sum <= max_output; });
        });
    };
    return fold(measure).and_then([&](std::size_t total) {
        return std::invoke(allocate, total, [&](std::span<To> buffer) {
            return fold([&](std::size_t written, std::span<const From> chunk) {
                return convert_chunk(chunk, buffer.subspan(written)).transform([written](std::size_t produced) { return written + produced; });
            }).and_then([total](std::size_t written) { return require(written == total, Rhino_error::failed); });
        });
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

class Text_rows {
public:
    auto try_units(std::wstring_view text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
        static_assert(std::same_as<ON__UINT16, std::uint16_t>);
        constexpr std::size_t max_units = static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(ON__UINT16);
        const auto points = text | std::views::transform([](wchar_t unit) static { return std::bit_cast<ON__UINT32>(unit); }) | std::ranges::to<std::vector>();
        return transcode_text<&ON_ConvertUTF32ToUTF16, ON__UINT16>(std::span{points}, max_units, [this](std::size_t total, auto write) -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
            const auto fill = [&] {
                const auto buffer = std::views::counted(std::pmr::polymorphic_allocator<>{&units_}.allocate_object<ON__UINT16>(total), static_cast<std::ptrdiff_t>(total));
                return std::invoke(write, buffer).transform([buffer] -> std::span<const std::uint16_t> { return buffer; });
            };
            return total == 0UZ ? std::expected<std::span<const std::uint16_t>, Rhino_error>{std::span{empty_text}.first(0UZ)} : fill();
        });
    }

    auto try_units(const ON_wString& text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> { return try_units(view_of(text)); }

    auto try_view(const auto& text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
        return try_units(text).transform([](std::span<const std::uint16_t> held) static noexcept { return rhino_text{.units = held.data(), .count = held.size()}; });
    }

    auto units(const auto& text) [[clang::lifetimebound]] -> std::span<const std::uint16_t> { return try_units(text).value_or(std::span{empty_text}.first(0UZ)); }

    auto view(const auto& text) [[clang::lifetimebound]] -> rhino_text { return try_view(text).value_or(rhino_text{.units = empty_text.data(), .count = 0UZ}); }

private:
    static constexpr std::array<std::uint16_t, 1> empty_text{};
    std::pmr::monotonic_buffer_resource units_{};
};

template <typename Value>
class Process_slots {
public:
    static auto slot_for(const ON_UUID& id) -> std::shared_ptr<Value> {
        [[clang::no_destroy]] static Registry registry;
        const std::scoped_lock lock{registry.guard};
        const auto found = registry.entries.find(id);
        return found != registry.entries.end() ? found->second : registry.entries.emplace(id, std::make_shared<Value>()).first->second;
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
    return std::views::indices(std::max(0, std::invoke(Count, table)))
           | std::views::transform([&table](int index) -> const Row& { return table[index]; })
           | std::views::filter([](const Row& row) static { return !row.IsDeleted(); });
}

inline constexpr auto uuid_less = [](const ON_UUID& left, const ON_UUID& right) static noexcept { return ON_UuidCompare(left, right) < 0; };

// --- [COMPONENTS]

inline auto reference_of(const rhino_object_component& stated) -> std::expected<std::optional<CRhinoObjRef>, Rhino_error> {
    return decode_optional(ON_UuidIsNil(std::bit_cast<ON_UUID>(stated.object.id)) ? std::nullopt : std::optional<const rhino_object_component&>{stated}, [](const rhino_object_component& held) static {
        const auto type = ON_COMPONENT_INDEX::Type(held.component.type);
        return require(std::cmp_equal(std::to_underlying(type), held.component.type), Rhino_error::invalid).and_then([&held, type] {
            return object_of(held.object).transform([&held, type](const CRhinoObject& object) {
                CRhinoObjRef reference{&object};
                reference.SetSelectionComponent(ON_COMPONENT_INDEX{type, held.component.index});
                return reference;
            });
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
    static_assert(std::same_as<ON__UINT16, std::uint16_t>);
    return elements_of(text.units, text.count).and_then([](std::span<const std::uint16_t> units) static {
        constexpr std::size_t max_wide =
            std::min<std::size_t>(static_cast<std::size_t>(ON_wString::MaximumStringLength), static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(wchar_t));
        return transcode_text<&ON_ConvertUTF16ToWideChar, wchar_t>(units, max_wide, [](std::size_t total, auto write) static -> std::expected<ON_wString, Rhino_error> {
            const auto populate = [&] {
                ON_wString wide;
                return present(wide.ReserveArray(total), Rhino_error::out_of_memory).and_then([&](wchar_t& first) {
                    return std::invoke(write, std::views::counted(&first, static_cast<std::ptrdiff_t>(total)))
                        .and_then([&] { return require(wide.SetLength(total) != nullptr, Rhino_error::failed); })
                        .transform([&wide] { return std::move(wide); });
                });
            };
            return total == 0UZ ? std::expected<ON_wString, Rhino_error>{} : populate();
        });
    });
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

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error>;

struct Dib_pixels {
    rhino_pixels pixels;
    std::vector<std::byte> converted;
};

auto dib_pixels_of(CRhinoDib& dib [[clang::lifetimebound]], std::optional<rhino_pixel_format> layout) -> std::expected<Dib_pixels, Rhino_error>;

auto read_dib_pixels(CRhinoDib& dib, std::invocable<const rhino_pixels&> auto read, std::optional<rhino_pixel_format> layout = std::nullopt) -> std::expected<void, Rhino_error> {
    return dib_pixels_of(dib, layout).and_then([&read](const Dib_pixels& view) { return std::invoke(read, view.pixels); });
}

inline auto rows_of(const rhino_pixels& pixels) {
    return require(pixels.data != nullptr && pixels.region.width >= 0 && pixels.region.height >= 0, Rhino_error::invalid)
        .and_then([&pixels] { return strided_bounds(static_cast<std::size_t>(pixels.region.height), static_cast<std::size_t>(pixels.region.width), pixels.pixel_size, pixels.stride, pixels.length); })
        .and_then([&pixels](const Strided_bounds& bounds) {
            return writable_bytes_of(pixels.data, pixels.length).transform([bounds, bottom_up = pixels.bottom_up](std::span<std::byte> bytes) {
                return std::views::indices(bounds.rows) | std::views::transform([bytes, bounds, bottom_up](std::size_t index) {
                    return bytes.subspan((bottom_up ? bounds.rows - 1U - index : index) * bounds.stride, bounds.row_bytes);
                });
            });
        });
}

}
