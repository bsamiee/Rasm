#include "rhino/document/editing.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>

#include "rhino/document/editing.hpp"
#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct User_data_cursor {
    using difference_type = std::ptrdiff_t;
    using value_type = ON_UserData;

    const ON_UserData* _Nullable current{};

    auto operator*() const noexcept -> const ON_UserData& { return *current; }

    auto operator++(int) noexcept -> User_data_cursor { return {.current = std::exchange(current, current->Next())}; }

    auto operator++() noexcept -> User_data_cursor& {
        (*this)++;
        return *this;
    }

    friend auto operator==(const User_data_cursor&, const User_data_cursor&) noexcept -> bool = default;
};

struct Unordered_digest {
    std::uint64_t count{};
    std::uint32_t xor_hash{};
    std::uint32_t sum_hash{};
};

struct User_data_identity {
    const ON_UUID& data;
    const ON_UUID& application;
    const ON_Xform& transform;

    friend auto operator==(const User_data_identity& lhs, const User_data_identity& rhs) -> bool {
        return lhs.data == rhs.data && lhs.application == rhs.application && lhs.transform == rhs.transform;
    }
};

constexpr auto line_profile = std::tuple{&ON_Linetype::LineCapStyle, &ON_Linetype::LineJoinStyle, &ON_Linetype::Width, &ON_Linetype::WidthUnits, &ON_Linetype::AlwaysModelDistances};

auto taper_of(const ON_Linetype& line [[clang::lifetimebound]]) -> std::span<const ON_2dPoint> {
    return values::borrowed(line.TaperPoints())
        .transform([](const ON_SimpleArray<ON_2dPoint>& points) static -> std::span<const ON_2dPoint> { return points; })
        .value_or(std::span<const ON_2dPoint>{});
}

auto userdata_identity(const ON_UserData& entry [[clang::lifetimebound]]) -> User_data_identity {
    return {.data = entry.m_userdata_uuid, .application = entry.m_application_uuid, .transform = entry.m_userdata_xform};
}

auto line_shapes(const ON_Linetype& line) -> ON_SimpleArray<const ON_LinetypeShape*> {
    ON_SimpleArray<const ON_LinetypeShape*> shapes;
    line.GetLinetypeShapes(shapes);
    return shapes;
}

struct Digest {
    std::uint32_t crc{0x9E3779B9U};

    auto bytes(std::span<const std::byte> held) const -> Digest { return {held.empty() ? crc : ON_CRC32(crc, held.size(), held.data())}; }

    auto rows(std::ranges::input_range auto&& held) const -> Digest {
        return std::ranges::fold_left(held, *this, [](Digest digest, const auto& row) static { return digest << row; });
    }

    // --- [SCALARS]

    template <std::integral Value>
        requires(!std::same_as<Value, bool>)
    auto operator<<(Value value) const -> Digest {
        return bytes(std::bit_cast<std::array<std::byte, sizeof(Value)>>(value));
    }

    auto operator<<(std::same_as<bool> auto value) const -> Digest { return *this << static_cast<std::uint8_t>(value); }

    template <typename Enum>
        requires std::is_enum_v<Enum>
    auto operator<<(Enum value) const -> Digest {
        return *this << std::to_underlying(value);
    }

    auto operator<<(double value) const -> Digest { return *this << std::bit_cast<std::uint64_t>(std::isnan(value) ? std::numeric_limits<double>::quiet_NaN() : value + 0.0); }

    auto operator<<(const ON_UUID& id) const -> Digest { return bytes(std::bit_cast<std::array<std::byte, sizeof(ON_UUID)>>(id)); }

    auto operator<<(const ON_Color& color) const -> Digest { return *this << static_cast<std::uint32_t>(static_cast<unsigned int>(color)); }

    auto operator<<(const ON_wString& text) const -> Digest { return {text.DataCRC((*this << text.UnsignedLength()).crc)}; }

    // --- [GEOMETRY]

    auto operator<<(const values::One_of<ON_2dPoint, ON_2dVector> auto& pair) const -> Digest { return *this << pair.x << pair.y; }

    auto operator<<(const values::One_of<ON_3dPoint, ON_3dVector> auto& triple) const -> Digest { return *this << triple.x << triple.y << triple.z; }

    auto operator<<(const ON_Plane& plane) const -> Digest { return *this << plane.origin << plane.xaxis << plane.yaxis << plane.zaxis; }

    auto operator<<(const ON_Xform& xform) const -> Digest { return rows(std::span{xform.m_xform} | std::views::join); }

    // --- [COLLECTIONS]

    template <typename Element>
    auto operator<<(std::span<const Element> held) const -> Digest {
        return (*this << held.size()).rows(held);
    }

    template <std::ranges::input_range Rows>
        requires requires(const Rows& held) {
            { held.UnsignedCount() } -> std::same_as<unsigned int>;
        }
    auto operator<<(const Rows& held) const -> Digest {
        return (*this << held.UnsignedCount()).rows(held);
    }

    template <typename Value>
    auto operator<<(std::optional<const Value&> held) const -> Digest {
        return held ? *this << true << *held : *this << false;
    }

    auto operator<<(const User_data_identity& held) const -> Digest { return *this << held.data << held.application << held.transform; }

    auto operator<<(const Unordered_digest& held) const -> Digest { return *this << held.count << held.xor_hash << held.sum_hash; }

    auto user_content(const ON_Object& object) const -> Digest;

    // --- [STYLES]

    auto operator<<(const ON_LinetypeSegment& segment) const -> Digest { return *this << segment.m_length << segment.m_seg_type; }

    auto operator<<(const ON_LinetypeShape& shape) const -> Digest {
        const Digest offset = *this << shape.LocalOffset();
        return values::borrowed(shape.Geometry()).transform([offset](const ON_Geometry& geometry) { return Digest{geometry.DataCRC(offset.crc)}; }).value_or(offset);
    }

    auto operator<<(const ON_Linetype& linetype) const -> Digest {
        const Digest segmented = std::apply([&](auto... member) { return ((*this << linetype.Name()) << ... << std::invoke(member, linetype)) << linetype.Segments(); }, line_profile);
        const auto taper = taper_of(linetype);
        const Digest counted = (segmented << static_cast<unsigned int>(taper.size())).rows(taper) << linetype.LinetypeShapeCount();
        const auto with_shapes = [&linetype, counted] {
            const Digest shaped = counted << linetype.ShapeSpacing() << linetype.ShapeGap() << linetype.ShapeLocalOffset();
            return shaped.rows(line_shapes(linetype) | std::views::transform([](const ON_LinetypeShape* shape) static { return values::borrowed(shape); }) | std::views::join);
        };
        return (linetype.LinetypeShapeCount() > 0 ? with_shapes() : counted).user_content(linetype);
    }

    auto operator<<(const ON_SectionStyle& style) const -> Digest {
        return user_content(style) << style.Name() << style.BackgroundFillMode() << style.BackgroundFillColor(false) << style.BackgroundFillColor(true) << style.BoundaryVisible()
                                   << style.BoundaryColor(false) << style.BoundaryColor(true) << style.BoundaryWidthScale() << style.BoundaryPlotWeightMillimeters() << style.SectionFillRule()
                                   << style.HatchIndex() << style.HatchScale() << style.HatchRotation() << style.HatchPatternPlotWeightMillimeters() << style.HatchColor(false)
                                   << style.HatchColor(true) << style.BoundaryLinetypeIndex() << values::borrowed(style.BoundaryLinetype());
    }

    auto operator<<(const ON_MeshParameters& parameters) const -> Digest { return {parameters.DataCRC(crc)}; }

    // --- [RENDERING]

    auto operator<<(const ON_DisplayMaterialRef& ref) const -> Digest { return *this << ref.m_viewport_id << ref.m_display_material_id; }

    auto operator<<(const ON_MaterialRef& ref) const -> Digest {
        return *this << ref.m_plugin_id << ref.m_material_id << ref.m_material_backface_id << ref.m_material_source << ref.m_material_index << ref.m_material_backface_index;
    }

    auto operator<<(const ON_MappingChannel& channel) const -> Digest { return *this << channel.m_mapping_id << channel.m_mapping_index << channel.m_mapping_channel_id << channel.m_object_xform; }

    auto operator<<(const ON_MappingRef& ref) const -> Digest { return *this << ref.m_plugin_id << ref.m_mapping_channels; }

    auto operator<<(const ON_ObjectRenderingAttributes& rendering) const -> Digest {
        return *this << rendering.m_bCastsShadows << rendering.m_bReceivesShadows << rendering.AdvancedTexturePreview() << rendering.m_materials << rendering.m_mappings;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::input_range Rows>
auto unordered(Rows&& rows, std::invocable<std::ranges::range_reference_t<Rows>> auto hash) -> Unordered_digest {
    return std::ranges::fold_left(std::forward<Rows>(rows) | std::views::transform(hash), Unordered_digest{}, [](Unordered_digest held, Digest entry) static {
        return Unordered_digest{.count = held.count + 1U, .xor_hash = held.xor_hash ^ entry.crc, .sum_hash = held.sum_hash + entry.crc};
    });
}

// --- [USER_DATA]

auto user_strings_of(const ON_Object& object [[clang::lifetimebound]]) -> std::span<const ON_UserString> {
    return values::borrowed(ON_UserStringList::FromObject(&object))
        .transform([](const ON_UserStringList& list) static -> std::span<const ON_UserString> { return list.m_e; })
        .value_or(std::span<const ON_UserString>{});
}

auto archived_user_data_of(const ON_Object& object [[clang::lifetimebound]]) {
    return std::ranges::subrange{User_data_cursor{.current = object.FirstUserData()}, User_data_cursor{}}
           | std::views::filter([](const ON_UserData& entry) static { return ON_UserStringList::Cast(&entry) == nullptr && entry.Archive(); });
}

auto payload_of(const ON_UserData& entry [[clang::lifetimebound]])
    -> std::variant<std::reference_wrapper<const ON_XMLUserData>, std::reference_wrapper<const ON_UnknownUserData>, std::reference_wrapper<const ON_UserData>> {
    const auto* const xml = dynamic_cast<const ON_XMLUserData*>(&entry);
    const auto* const unknown = ON_UnknownUserData::Cast(&entry);
    const auto held = [](const auto& payload) static -> decltype(payload_of(entry)) { return std::cref(payload); };
    return xml != nullptr ? held(*xml) : (unknown != nullptr ? held(*unknown) : held(entry));
}

auto unknown_bytes_of(const ON_UnknownUserData& unknown [[clang::lifetimebound]]) -> std::span<const std::byte> {
    return values::bytes_of(unknown.m_buffer, static_cast<std::size_t>(std::max(0, unknown.m_sizeof_buffer))).value_or(std::span<const std::byte>{});
}

auto user_data_entry_same(const ON_UserData& lhs, const ON_UserData& rhs) -> bool {
    const auto same_payload = values::Overloaded{
        [](std::reference_wrapper<const ON_XMLUserData> left, std::reference_wrapper<const ON_XMLUserData> right) static {
            return left.get().XMLRootForRead().DataCRC(0U, true) == right.get().XMLRootForRead().DataCRC(0U, true);
        },
        [](std::reference_wrapper<const ON_UnknownUserData> left, std::reference_wrapper<const ON_UnknownUserData> right) static {
            return left.get().m_unknownclass_uuid == right.get().m_unknownclass_uuid && left.get().m_sizeof_buffer == right.get().m_sizeof_buffer
                   && std::ranges::equal(unknown_bytes_of(left.get()), unknown_bytes_of(right.get()));
        },
        [](std::reference_wrapper<const ON_UserData> left, std::reference_wrapper<const ON_UserData> right) static {
            return left.get().UserDataClassUuid() == right.get().UserDataClassUuid() && left.get().DataCRC(0U) == right.get().DataCRC(0U);
        },
        []<typename Left, typename Right>(std::reference_wrapper<Left>, std::reference_wrapper<Right>) static { return false; }
    };
    return userdata_identity(lhs) == userdata_identity(rhs) && std::visit(same_payload, payload_of(lhs), payload_of(rhs));
}

auto user_content_same(const ON_Object& lhs, const ON_Object& rhs) -> bool {
    const auto same_string = [](const ON_UserString& left, const ON_UserString& right) static {
        return values::view_of(left.m_key) == values::view_of(right.m_key) && values::view_of(left.m_string_value) == values::view_of(right.m_string_value);
    };
    return std::ranges::is_permutation(user_strings_of(lhs), user_strings_of(rhs), same_string)
           && std::ranges::is_permutation(archived_user_data_of(lhs), archived_user_data_of(rhs), user_data_entry_same);
}

auto linetype_same(const ON_Linetype& lhs, const ON_Linetype& rhs) -> bool {
    const auto same_shape = [](const ON_LinetypeShape* left, const ON_LinetypeShape* right) static {
        const auto same_geometry = [](const ON_Geometry* first, const ON_Geometry* second) static {
            return first == second || (first != nullptr && second != nullptr && RhinoCompareGeometry(first, second));
        };
        return left == right || (left != nullptr && right != nullptr && ON_CompareDouble(left->LocalOffset(), right->LocalOffset()) == 0 && same_geometry(left->Geometry(), right->Geometry()));
    };
    const bool same_profile = std::apply([&](auto... member) { return (std::is_eq(std::invoke(member, lhs) <=> std::invoke(member, rhs)) && ...); }, line_profile);
    return same_profile && std::ranges::equal(lhs.Segments(), rhs.Segments()) && std::ranges::equal(taper_of(lhs), taper_of(rhs))
           && lhs.LinetypeShapeCount() == rhs.LinetypeShapeCount()
           && (lhs.LinetypeShapeCount() == 0
               || (ON_CompareDouble(lhs.ShapeSpacing(), rhs.ShapeSpacing()) == 0 && ON_CompareDouble(lhs.ShapeGap(), rhs.ShapeGap()) == 0 && lhs.ShapeLocalOffset() == rhs.ShapeLocalOffset()
                   && std::ranges::equal(line_shapes(lhs), line_shapes(rhs), same_shape)));
}

auto attributes_match(const ON_3dmObjectAttributes& lhs, const ON_3dmObjectAttributes& rhs) -> bool {
    const auto same = [](const auto* first, const auto* second, auto compare) static {
        return first == second
               || (first != nullptr && second != nullptr && (first->Id() == second->Id() || ON_UuidIsNil(first->Id()) || ON_UuidIsNil(second->Id()))
                   && ON_ModelComponent::CompareNameExact(*first, *second) == 0 && compare(*first, *second) && user_content_same(*first, *second));
    };
    const auto same_section = [&](const ON_SectionStyle& first, const ON_SectionStyle& second) {
        return first.SectionAttributesEqual(second) && same(first.BoundaryLinetype(), second.BoundaryLinetype(), linetype_same);
    };
    const auto without_styles = [](ON_3dmObjectAttributes held) static {
        held.RemoveCustomLinetype();
        held.RemoveCustomSectionStyle();
        return held;
    };
    const bool shared = lhs.CustomLinetype() == rhs.CustomLinetype() && lhs.CustomSectionStyle() == rhs.CustomSectionStyle();
    return (shared ? lhs == rhs
                   : same(lhs.CustomLinetype(), rhs.CustomLinetype(), linetype_same) && same(lhs.CustomSectionStyle(), rhs.CustomSectionStyle(), same_section)
                         && without_styles(lhs) == without_styles(rhs))
           && user_content_same(lhs, rhs);
}

auto user_data_digest(const ON_UserData& entry) -> Digest {
    const Digest head = Digest{} << userdata_identity(entry);
    return payload_of(entry).visit(values::Overloaded{
        [head](std::reference_wrapper<const ON_XMLUserData> xml) { return Digest{xml.get().XMLRootForRead().DataCRC(head.crc, true)}; },
        [head](
            std::reference_wrapper<const ON_UnknownUserData> unknown) { return (head << unknown.get().m_unknownclass_uuid << unknown.get().m_sizeof_buffer).bytes(unknown_bytes_of(unknown.get())); },
        [head](std::reference_wrapper<const ON_UserData> other) { return head << other.get().UserDataClassUuid() << other.get().DataCRC(0U); }
    });
}

auto Digest::user_content(const ON_Object& object) const -> Digest {
    return *this << unordered(user_strings_of(object), [](const ON_UserString& entry) static { return Digest{} << entry.m_key << entry.m_string_value; })
                 << unordered(archived_user_data_of(object), user_data_digest);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attributes_crc(const ON_3dmObjectAttributes& attributes, std::uint32_t seed) -> std::uint32_t {
    bool active_overrides{};
    const ON_UuidList& overrides = attributes.GetActiveInViewportOverrides(active_overrides);
    const Digest identified = Digest{seed} << attributes.m_uuid << attributes.m_name << attributes.m_url << attributes.m_layer_index << attributes.m_linetype_index << attributes.m_material_index
                                           << attributes.m_color << attributes.m_plot_color << attributes.m_display_order << attributes.m_plot_weight_mm << attributes.m_object_decoration
                                           << attributes.m_wire_density << attributes.m_viewport_id << attributes.m_space << attributes.IsVisible() << attributes.Mode() << attributes.ColorSource()
                                           << attributes.PlotColorSource() << attributes.PlotWeightSource() << attributes.MaterialSource() << attributes.LinetypeSource()
                                           << attributes.ObjectFrame(ON_COMPONENT_INDEX{});
    const Digest styled = identified << std::views::counted(attributes.GroupList(), attributes.GroupCount()) << attributes.m_dmref << attributes.m_rendering_attributes
                                     << attributes.SectionAttributesSource() << attributes.SectionStyleIndex() << attributes.LinetypePatternScale() << attributes.HatchBackgroundFillColor(false)
                                     << attributes.HatchBackgroundFillColor(true) << attributes.HatchBoundaryVisible() << attributes.HatchBoundaryColor(false) << attributes.HatchBoundaryColor(true)
                                     << attributes.HatchBoundaryColorSource(false) << attributes.HatchBoundaryColorSource(true) << attributes.HatchBoundaryPlotWeightMillimeters()
                                     << attributes.DetailBackgroundVisible() << attributes.ClippingPlaneLabelStyle() << attributes.MarkupId();
    const Digest customized = styled << values::borrowed(attributes.CustomSectionStyle()) << values::borrowed(attributes.CustomLinetype()) << active_overrides
                                     << std::views::counted(overrides.Array(), overrides.Count()) << attributes.GetEnableCustomRenderMeshParameters()
                                     << values::borrowed(attributes.CustomRenderMeshParameters());
    return customized.user_content(attributes).crc;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rhino_undo_result* result) noexcept {
    return values::boundary(values::borrowed(result), [document, minimum, budget] {
        return values::build_from(
            [budget](int kept, CRhinoDoc& found) {
                const int removed = found.CullUndoRecords(kept, budget);
                return rhino_undo_result{.remaining_bytes = found.UndoRecordMemorySize(), .records_removed = removed, .reserved = 0U};
            },
            values::bounded_count<int>(minimum),
            document_at(document));
    });
}

extern "C" rhino_status rhino_undo_stats_read(uint32_t document, rhino_undo_stats* stats) noexcept {
    return values::boundary(values::borrowed(stats), [document] {
        return document_at(document).transform([](const CRhinoDoc& found) static {
            return rhino_undo_stats{
                .memory_bytes = static_cast<std::uint64_t>(found.UndoRecordMemorySize()), .record_count = static_cast<std::uint32_t>(std::max(0, found.UndoRecordCount())), .reserved = 0U
            };
        });
    });
}

extern "C" rhino_status rhino_attributes_same(const void* lhs, const void* rhs, bool* same) noexcept {
    return values::boundary(values::borrowed(same), [lhs, rhs] {
        return values::build_from([](const ON_3dmObjectAttributes& left, const ON_3dmObjectAttributes& right) static { return &left == &right || attributes_match(left, right); },
            values::as<ON_3dmObjectAttributes>(lhs),
            values::as<ON_3dmObjectAttributes>(rhs));
    });
}

extern "C" rhino_status rhino_attributes_crc(const void* attributes, uint32_t seed, uint32_t* crc) noexcept {
    return values::boundary(values::borrowed(crc),
        [attributes, seed] { return values::as<ON_3dmObjectAttributes>(attributes).transform([seed](const ON_3dmObjectAttributes& found) { return attributes_crc(found, seed); }); });
}

extern "C" rhino_status rhino_dimstyle_hash_read(const void* dimstyle, rhino_sha1* hash) noexcept {
    return values::boundary(values::borrowed(hash), [dimstyle] {
        return values::as<ON_DimStyle>(dimstyle).transform([](const ON_DimStyle& found) static {
            static_assert(sizeof(rhino_sha1) == sizeof(ON_SHA1_Hash::m_digest));
            return std::bit_cast<rhino_sha1>(std::to_array(found.ContentHash().m_digest));
        });
    });
}

extern "C" rhino_status rhino_hatchpattern_same(const void* lhs, const void* rhs, bool* same) noexcept {
    return values::boundary(values::borrowed(same), [lhs, rhs] {
        return values::build_from(
            [](const ON_HatchPattern& left, const ON_HatchPattern& right) static {
                return &left == &right
                       || (ON_HatchPattern::Compare(left, right) == 0 && ON_ModelComponent::CompareNameExact(left, right) == 0
                           && values::view_of(left.Description()) == values::view_of(right.Description()) && left.ParentId() == right.ParentId() && user_content_same(left, right));
            },
            values::as<ON_HatchPattern>(lhs),
            values::as<ON_HatchPattern>(rhs));
    });
}

extern "C" rhino_status rhino_hatch_loop_count(const void* hatch, int32_t* count) noexcept {
    return values::boundary(
        values::borrowed(count), [hatch] { return values::as<ON_Hatch>(hatch).transform([](const ON_Hatch& found) static { return static_cast<std::int32_t>(found.LoopCount()); }); });
}

}
