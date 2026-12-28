#include "components.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "components.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/text.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::document {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto line_profile = std::tuple{&ON_Linetype::LineCapStyle, &ON_Linetype::LineJoinStyle, &ON_Linetype::Width, &ON_Linetype::WidthUnits, &ON_Linetype::AlwaysModelDistances};

// --- [TYPES] ---------------------------------------------------------------------------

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

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [USER_DATA]

namespace {

auto user_strings_of(const ON_Object& object [[clang::lifetimebound]]) -> std::span<const ON_UserString> {
    return borrowed(ON_UserStringList::FromObject(&object))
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
    const auto same_payload = Overloaded{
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
    return lhs.m_userdata_uuid == rhs.m_userdata_uuid && lhs.m_application_uuid == rhs.m_application_uuid && lhs.m_userdata_xform == rhs.m_userdata_xform
           && std::visit(same_payload, payload_of(lhs), payload_of(rhs));
}

auto user_content_same(const ON_Object& lhs, const ON_Object& rhs) -> bool {
    const auto same_string = [](const ON_UserString& left, const ON_UserString& right) static {
        return values::view_of(left.m_key) == values::view_of(right.m_key) && values::view_of(left.m_string_value) == values::view_of(right.m_string_value);
    };
    return std::ranges::is_permutation(user_strings_of(lhs), user_strings_of(rhs), same_string)
           && std::ranges::is_permutation(archived_user_data_of(lhs), archived_user_data_of(rhs), user_data_entry_same);
}

}

// --- [LINES]

namespace {

auto taper_of(const ON_Linetype& line [[clang::lifetimebound]]) -> std::span<const ON_2dPoint> {
    return borrowed(line.TaperPoints()).transform([](const ON_SimpleArray<ON_2dPoint>& points) static -> std::span<const ON_2dPoint> { return points; }).value_or(std::span<const ON_2dPoint>{});
}

auto line_shapes(const ON_Linetype& line) -> ON_SimpleArray<const ON_LinetypeShape*> {
    ON_SimpleArray<const ON_LinetypeShape*> shapes;
    line.GetLinetypeShapes(shapes);
    return shapes;
}

}

// --- [EQUALITY]

namespace {

struct Same_content {
    auto operator()(const ON_3dmObjectAttributes& first, const ON_3dmObjectAttributes& second) const -> bool {
        const auto without_styles = [](ON_3dmObjectAttributes held) static {
            held.RemoveCustomLinetype();
            held.RemoveCustomSectionStyle();
            return held;
        };
        const bool shared = first.CustomLinetype() == second.CustomLinetype() && first.CustomSectionStyle() == second.CustomSectionStyle();
        return (shared ? first == second
                       : same(first.CustomLinetype(), second.CustomLinetype()) && same(first.CustomSectionStyle(), second.CustomSectionStyle()) && without_styles(first) == without_styles(second))
               && user_content_same(first, second);
    }

    auto operator()(const ON_DimStyle& first, const ON_DimStyle& second) const -> bool { return first.ParentId() == second.ParentId() && first.ContentHash() == second.ContentHash(); }

    auto operator()(const ON_HatchPattern& first, const ON_HatchPattern& second) const -> bool {
        return first.ParentId() == second.ParentId() && ON_HatchPattern::Compare(first, second) == 0 && values::view_of(first.Description()) == values::view_of(second.Description());
    }

    auto operator()(const ON_Linetype& first, const ON_Linetype& second) const -> bool {
        const auto same_geometry = [](const ON_Geometry* left, const ON_Geometry* right) static { return left == right || (left != nullptr && right != nullptr && RhinoCompareGeometry(left, right)); };
        const auto same_shape = [same_geometry](const ON_LinetypeShape* left, const ON_LinetypeShape* right) {
            return left == right || (left != nullptr && right != nullptr && ON_CompareDouble(left->LocalOffset(), right->LocalOffset()) == 0 && same_geometry(left->Geometry(), right->Geometry()));
        };
        const bool same_profile = std::apply([&](auto... member) { return (std::is_eq(std::invoke(member, first) <=> std::invoke(member, second)) && ...); }, line_profile);
        return same_profile && std::ranges::equal(first.Segments(), second.Segments()) && std::ranges::equal(taper_of(first), taper_of(second))
               && first.LinetypeShapeCount() == second.LinetypeShapeCount()
               && (first.LinetypeShapeCount() == 0
                   || (ON_CompareDouble(first.ShapeSpacing(), second.ShapeSpacing()) == 0 && ON_CompareDouble(first.ShapeGap(), second.ShapeGap()) == 0
                       && first.ShapeLocalOffset() == second.ShapeLocalOffset() && std::ranges::equal(line_shapes(first), line_shapes(second), same_shape)));
    }

    auto operator()(const ON_SectionStyle& first, const ON_SectionStyle& second) const -> bool {
        return first.SectionAttributesEqual(second) && same(first.BoundaryLinetype(), second.BoundaryLinetype());
    }

    template <std::derived_from<ON_ModelComponent> Kind>
    auto same(const Kind* _Nullable first, const Kind* _Nullable second) const -> bool {
        return first == second
               || (first != nullptr && second != nullptr && (first->Id() == second->Id() || ON_UuidIsNil(first->Id()) || ON_UuidIsNil(second->Id()))
                   && ON_ModelComponent::CompareNameExact(*first, *second) == 0 && (*this)(*first, *second) && user_content_same(*first, *second));
    }

    auto same(const ON_3dmObjectAttributes* _Nonnull first, const ON_3dmObjectAttributes* _Nonnull second) const -> bool { return first == second || (*this)(*first, *second); }
};

}

// --- [HASHES]

namespace {

struct Digest {
    ON_SHA1 hashed{};

    auto bytes(this Digest self, std::span<const std::byte> held) -> Digest {
        self.hashed.AccumulateBytes(held.data(), held.size());
        return self;
    }

    auto rows(this const Digest& self, std::ranges::input_range auto&& held) -> Digest {
        return std::ranges::fold_left(held, self, [](const Digest& digest, const auto& row) static { return digest << row; });
    }

    auto unordered(this const Digest& self, std::ranges::input_range auto&& held, auto digest_of) -> Digest {
        auto hashes = held | std::views::transform([&digest_of](const auto& row) { return std::to_array(std::invoke(digest_of, row).hashed.Hash().m_digest); }) | std::ranges::to<std::vector>();
        std::ranges::sort(hashes);
        return std::ranges::fold_left(hashes, self << hashes.size(), [](const Digest& digest, const auto& hash) static { return digest.bytes(std::as_bytes(std::span{hash})); });
    }

    auto user_content(this const Digest& self, const ON_Object& object) -> Digest {
        return self.unordered(user_strings_of(object), [](const ON_UserString& entry) static { return Digest{} << entry.m_key << entry.m_string_value; })
            .unordered(archived_user_data_of(object), [](const ON_UserData& entry) static { return Digest{} << entry; });
    }

    // --- [SCALARS]

    template <std::integral Value>
    auto operator<<(Value value) const -> Digest {
        return bytes(std::as_bytes(std::span{&value, 1U}));
    }

    template <typename Enum>
        requires std::is_enum_v<Enum>
    auto operator<<(Enum value) const -> Digest {
        return *this << std::to_underlying(value);
    }

    auto operator<<(this Digest self, double value) -> Digest {
        self.hashed.AccumulateDouble(std::isnan(value) ? std::numeric_limits<double>::quiet_NaN() : value);
        return self;
    }

    auto operator<<(this Digest self, const ON_UUID& id) -> Digest {
        self.hashed.AccumulateId(id);
        return self;
    }

    auto operator<<(const ON_Color& color) const -> Digest { return *this << static_cast<std::uint32_t>(static_cast<unsigned int>(color)); }

    auto operator<<(const ON_wString& text) const -> Digest {
        Digest counted = *this << text.UnsignedLength();
        counted.hashed.AccumulateString(text);
        return counted;
    }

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

    auto operator<<(const ON_UserData& entry) const -> Digest {
        const Digest head = *this << entry.m_userdata_uuid << entry.m_application_uuid << entry.m_userdata_xform;
        return payload_of(entry).visit(Overloaded{
            [&head](std::reference_wrapper<const ON_XMLUserData> xml) { return head << xml.get().XMLRootForRead().DataCRC(0U, true); },
            [&head](std::reference_wrapper<const ON_UnknownUserData> unknown) {
                return (head << unknown.get().m_unknownclass_uuid << unknown.get().m_sizeof_buffer).bytes(unknown_bytes_of(unknown.get()));
            },
            [&head](std::reference_wrapper<const ON_UserData> other) { return head << other.get().UserDataClassUuid() << other.get().DataCRC(0U); }
        });
    }

    // --- [STYLES]

    auto operator<<(const ON_LinetypeSegment& segment) const -> Digest { return *this << segment.m_length << segment.m_seg_type; }

    auto operator<<(const ON_LinetypeShape& shape) const -> Digest {
        return *this << shape.LocalOffset() << borrowed(shape.Geometry()).transform([](const ON_Geometry& geometry) static { return geometry.DataCRC(0U); }).value_or(0U);
    }

    auto operator<<(const ON_Linetype& linetype) const -> Digest {
        const Digest profiled = std::apply([&](auto... member) { return ((*this << linetype.Name()) << ... << std::invoke(member, linetype)); }, line_profile);
        const Digest counted = profiled << linetype.Segments() << taper_of(linetype) << linetype.LinetypeShapeCount();
        const auto with_shapes = [&linetype, &counted] {
            const Digest spaced = counted << linetype.ShapeSpacing() << linetype.ShapeGap() << linetype.ShapeLocalOffset();
            return spaced.rows(line_shapes(linetype) | std::views::transform([](const ON_LinetypeShape* shape) static { return borrowed(shape); }) | std::views::join);
        };
        return (linetype.LinetypeShapeCount() > 0 ? with_shapes() : counted).user_content(linetype);
    }

    auto operator<<(const ON_SectionStyle& style) const -> Digest {
        return user_content(style) << style.Name() << style.BackgroundFillMode() << style.BackgroundFillColor(false) << style.BackgroundFillColor(true) << style.BoundaryVisible()
                                   << style.BoundaryColor(false) << style.BoundaryColor(true) << style.BoundaryWidthScale() << style.BoundaryPlotWeightMillimeters() << style.SectionFillRule()
                                   << style.HatchIndex() << style.HatchScale() << style.HatchRotation() << style.HatchPatternPlotWeightMillimeters() << style.HatchColor(false)
                                   << style.HatchColor(true) << style.BoundaryLinetypeIndex() << borrowed(style.BoundaryLinetype());
    }

    auto operator<<(const ON_DimStyle& style) const -> Digest {
        Digest named = *this << style.ParentId() << style.Name();
        named.hashed.AccumulateSubHash(style.ContentHash());
        return named.user_content(style);
    }

    auto operator<<(const ON_HatchLine& line) const -> Digest { return *this << line.AngleRadians() << line.Base() << line.Offset() << line.Dashes(); }

    auto operator<<(const ON_HatchPattern& pattern) const -> Digest {
        return user_content(pattern) << pattern.ParentId() << pattern.Name() << pattern.Description() << pattern.FillType() << pattern.PatternUnitSystem() << pattern.AlwaysModelDistances()
                                     << pattern.HatchLines();
    }

    // --- [ATTRIBUTES]

    auto operator<<(const ON_DisplayMaterialRef& ref) const -> Digest { return *this << ref.m_viewport_id << ref.m_display_material_id; }

    auto operator<<(const ON_MaterialRef& ref) const -> Digest {
        return *this << ref.m_plugin_id << ref.m_material_id << ref.m_material_backface_id << ref.m_material_source << ref.m_material_index << ref.m_material_backface_index;
    }

    auto operator<<(const ON_MappingChannel& channel) const -> Digest { return *this << channel.m_mapping_id << channel.m_mapping_index << channel.m_mapping_channel_id << channel.m_object_xform; }

    auto operator<<(const ON_MappingRef& ref) const -> Digest { return *this << ref.m_plugin_id << ref.m_mapping_channels; }

    auto operator<<(const ON_ObjectRenderingAttributes& rendering) const -> Digest {
        return *this << rendering.m_bCastsShadows << rendering.m_bReceivesShadows << rendering.AdvancedTexturePreview() << rendering.m_materials << rendering.m_mappings;
    }

    auto operator<<(const ON_MeshParameters& parameters) const -> Digest { return *this << parameters.DataCRC(0U); }

    auto operator<<(const ON_3dmObjectAttributes& attributes) const -> Digest {
        bool active_overrides{};
        const ON_UuidList& overrides = attributes.GetActiveInViewportOverrides(active_overrides);
        const Digest identified = *this << attributes.m_uuid << attributes.m_name << attributes.m_url << attributes.m_layer_index << attributes.m_linetype_index << attributes.m_material_index
                                        << attributes.m_color << attributes.m_plot_color << attributes.m_display_order << attributes.m_plot_weight_mm << attributes.m_object_decoration
                                        << attributes.m_wire_density << attributes.m_viewport_id << attributes.m_space << attributes.IsVisible() << attributes.Mode() << attributes.ColorSource()
                                        << attributes.PlotColorSource() << attributes.PlotWeightSource() << attributes.MaterialSource() << attributes.LinetypeSource()
                                        << attributes.ObjectFrame(ON_COMPONENT_INDEX{});
        const Digest styled = identified << std::views::counted(attributes.GroupList(), attributes.GroupCount()) << attributes.m_dmref << attributes.m_rendering_attributes
                                         << attributes.SectionAttributesSource() << attributes.SectionStyleIndex() << attributes.LinetypePatternScale() << attributes.HatchBackgroundFillColor(false)
                                         << attributes.HatchBackgroundFillColor(true) << attributes.HatchBoundaryVisible() << attributes.HatchBoundaryColor(false)
                                         << attributes.HatchBoundaryColor(true) << attributes.HatchBoundaryColorSource(false) << attributes.HatchBoundaryColorSource(true)
                                         << attributes.HatchBoundaryPlotWeightMillimeters() << attributes.DetailBackgroundVisible() << attributes.ClippingPlaneLabelStyle() << attributes.MarkupId();
        const Digest customized = styled << borrowed(attributes.CustomSectionStyle()) << borrowed(attributes.CustomLinetype()) << active_overrides
                                         << std::views::counted(overrides.Array(), overrides.Count()) << attributes.GetEnableCustomRenderMeshParameters()
                                         << borrowed(attributes.CustomRenderMeshParameters());
        return customized.user_content(attributes);
    }
};

struct Component {
    std::variant<std::reference_wrapper<const ON_3dmObjectAttributes>,
        std::reference_wrapper<const ON_DimStyle>,
        std::reference_wrapper<const ON_HatchPattern>,
        std::reference_wrapper<const ON_Linetype>,
        std::reference_wrapper<const ON_SectionStyle>>
        held;

    static auto of(const void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<Component, values::Rhino_error> {
        return values::present(static_cast<const ON_Object*>(lent), values::Rhino_error::invalid).and_then([](const ON_Object& object) static {
            const auto found = as<ON_3dmObjectAttributes>(object)
                                   .or_else([&object] { return as<ON_DimStyle>(object); })
                                   .or_else([&object] { return as<ON_HatchPattern>(object); })
                                   .or_else([&object] { return as<ON_Linetype>(object); })
                                   .or_else([&object] { return as<ON_SectionStyle>(object); });
            return values::present(found, values::Rhino_error::mismatched);
        });
    }

    auto same(const Component& other) const -> bool {
        return std::visit(
            Overloaded{
                []<typename Kind>(std::reference_wrapper<const Kind> first, std::reference_wrapper<const Kind> second) static { return Same_content{}.same(&first.get(), &second.get()); },
                []<typename First, typename Second>(std::reference_wrapper<First>, std::reference_wrapper<Second>) static { return false; }
            },
            held,
            other.held);
    }

    auto hash() const -> rhino_sha1 {
        static_assert(sizeof(rhino_sha1) == sizeof(ON_SHA1_Hash::m_digest));
        const Digest digest = held.visit(Overloaded{
            [](std::reference_wrapper<const ON_3dmObjectAttributes> attributes) static { return Digest{} << attributes.get(); },
            []<std::derived_from<ON_ModelComponent> Kind>(std::reference_wrapper<const Kind> component) static { return Digest{} << component.get().Id() << component.get(); }
        });
        return std::bit_cast<rhino_sha1>(std::to_array(digest.hashed.Hash().m_digest));
    }

private:
    template <std::derived_from<ON_Object> Kind>
    static auto as(const ON_Object& object [[clang::lifetimebound]]) -> std::optional<Component> {
        return borrowed(Kind::Cast(&object)).transform([](const Kind& found) static { return Component{std::cref(found)}; });
    }
};

}

extern "C" rhino_status rhino_component_same(const void* first, const void* second, bool* same) noexcept {
    return values::boundary(borrowed(same), [first, second] { return values::build_from(&Component::same, Component::of(first), Component::of(second)); });
}

extern "C" rhino_status rhino_component_hash_read(const void* component, rhino_sha1* hash) noexcept {
    return values::boundary(borrowed(hash), [component] { return Component::of(component).transform(&Component::hash); });
}

// --- [ATTRIBUTES]

auto is_display_mode(const ON_DisplayMaterialRef& ref) -> bool { return ref.m_display_material_id != ON_DisplayMaterialRef::m_invisible_in_detail_id; }

auto display_modes_of(std::span<const std::reference_wrapper<const ON_3dmObjectAttributes>> attributes) -> std::vector<rhino_display_mode_override> {
    std::vector<rhino_display_mode_override> overrides;
    std::ranges::for_each(std::views::indices(attributes.size()), [&](std::size_t index) {
        overrides.append_range(attributes[index].get().m_dmref | std::views::filter(is_display_mode) | std::views::transform([index](const ON_DisplayMaterialRef& ref) {
            return rhino_display_mode_override{
                .attributes = static_cast<std::uint32_t>(index), .viewport = std::bit_cast<rhino_uuid>(ref.m_viewport_id), .mode = std::bit_cast<rhino_uuid>(ref.m_display_material_id)
            };
        }));
    });
    return overrides;
}

auto erase_display_modes(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport) -> std::expected<void, values::Rhino_error> {
    auto& refs = attributes.m_dmref;
    const auto removed = std::ranges::remove_if(refs, [&viewport](const ON_DisplayMaterialRef& ref) { return is_display_mode(ref) && ref.m_viewport_id == viewport; });
    refs.SetCount(refs.Count() - static_cast<int>(removed.size()));
    return {};
}

auto add_display_mode(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport, const ON_UUID& mode) -> std::expected<void, values::Rhino_error> {
    return values::require(mode != ON_DisplayMaterialRef::m_invisible_in_detail_id, values::Rhino_error::invalid).and_then([&] {
        ON_DisplayMaterialRef entry;
        entry.m_viewport_id = viewport;
        entry.m_display_material_id = mode;
        return values::require(attributes.AddDisplayMaterialRef(entry) || std::ranges::contains(attributes.m_dmref, entry), values::Rhino_error::declined);
    });
}

auto move_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::int32_t position) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_DECAL_CRC> order;
    decals.GetDecalCRCs(order);
    const auto found = std::ranges::find(order, crc);
    return values::require(found != order.end(), values::Rhino_error::missing)
        .and_then([&] { return values::require(std::ranges::find(std::next(found), order.end(), crc) == order.end(), values::Rhino_error::mismatched); })
        .and_then([&] { return values::require(position >= 0 && position < order.Count(), values::Rhino_error::out_of_range); })
        .and_then([&] {
            const auto held = std::ranges::distance(order.begin(), found);
            const auto anchor = position == 0 || position == held ? ON_NIL_DECAL_CRC : order[position > held ? position : position - 1];
            return values::require(anchor == ON_NIL_DECAL_CRC || std::ranges::count(order, anchor) == 1, values::Rhino_error::mismatched).and_then([&] {
                return values::require(position == held || decals.MoveDecalAfter(crc, anchor), values::Rhino_error::declined);
            });
        });
}

auto store_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, const ON_Decal& decal) -> std::expected<std::uint32_t, values::Rhino_error> {
    const auto next = static_cast<std::uint32_t>(decal.DecalCRC());
    return values::require(decals.UpdateDecal(crc, decal), values::Rhino_error::declined).transform([next] { return next; });
}

auto modify_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::invocable<ON_Decal&> auto modify) -> std::expected<std::uint32_t, values::Rhino_error> {
    const std::unique_ptr<ON_Decal> current{decals.NewDecalForWrite(crc)};
    return values::present(current.get(), values::Rhino_error::missing).transform([&modify](ON_Decal& held) {
        std::invoke(modify, held);
        return static_cast<std::uint32_t>(held.DecalCRC());
    });
}

auto edit_decals(ON_3dmObjectAttributes& attributes, const rhino_decal_edit& edit) -> std::expected<std::uint32_t, values::Rhino_error> {
    ON_DecalObjectAttributesWrapper decals{attributes};
    const auto edited = values::visit_enumerator(edit.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_update>) {
                return values::present(static_cast<const ON_Decal*>(edit.data.decal), values::Rhino_error::invalid).and_then([&](const ON_Decal& decal) {
                    return store_decal(decals, edit.crc, decal);
                });
            },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_transform>) {
                return values::check(std::bit_cast<ON_Xform>(edit.data.transform)).and_then([&](const ON_Xform& by) {
                    return modify_decal(decals, edit.crc, [&by](ON_Decal& decal) { decal.ApplyTransformation(by); });
                });
            },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_show>) { return modify_decal(decals, edit.crc, [&edit](ON_Decal& decal) { decal.SetIsVisible(edit.data.visible); }); },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_order>) { return move_decal(decals, edit.crc, edit.data.position).transform([&] { return edit.crc; }); },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_cull>) {
                return values::require(decals.CullIdenticalDecals(), values::Rhino_error::declined).transform([] static { return ON_NIL_DECAL_CRC; });
            }
        });
    return edited.transform([&attributes](std::uint32_t crc) {
        attributes.UserDataChanged(ON_3dmObjectAttributes::UserDataType::Decals);
        return crc;
    });
}

}

extern "C" rhino_status rhino_attributes_decal_edit(void* attributes, const rhino_decal_edit* edit, uint32_t* crc) noexcept {
    return values::boundary(
        borrowed(crc),
        [attributes](
            const rhino_decal_edit& change) { return as_mutable<ON_3dmObjectAttributes>(attributes).and_then([&change](ON_3dmObjectAttributes& target) { return edit_decals(target, change); }); },
        borrowed(edit));
}

extern "C" rhino_status rhino_attributes_display_modes_read(const void* _Nonnull const* _Nullable attributes, size_t count, rhino_rows overrides) noexcept {
    return values::boundary(
        [attributes, count](const rhino_rows& receiver) {
            return values::bounded_count<std::uint32_t>(count)
                .and_then([&](std::uint32_t) { return values::elements_of(attributes, count); })
                .and_then([](std::span<const void* const> held) static { return traverse(held, [](const void* lent) static { return values::as<ON_3dmObjectAttributes>(lent); }); })
                .transform([&receiver](const std::vector<std::reference_wrapper<const ON_3dmObjectAttributes>>& read) { values::deliver(receiver, display_modes_of(read)); });
        },
        values::receiver_of(overrides));
}

extern "C" rhino_status rhino_attributes_display_mode_set(void* attributes, rhino_uuid viewport, rhino_uuid mode) noexcept {
    return values::boundary([=] {
        return as_mutable<ON_3dmObjectAttributes>(attributes).and_then([view = std::bit_cast<ON_UUID>(viewport), wanted = std::bit_cast<ON_UUID>(mode)](ON_3dmObjectAttributes& target) {
            return ON_UuidIsNil(wanted) ? erase_display_modes(target, view) : add_display_mode(target, view, wanted);
        });
    });
}

extern "C" rhino_status rhino_attributes_apply_parental_control(void* attributes, const void* parent_attributes, const void* parent_layer, uint32_t control_limits) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [control_limits](ON_3dmObjectAttributes& target, const ON_3dmObjectAttributes& parent, const ON_Layer& layer) { target.ApplyParentalControl(parent, layer, control_limits); },
            as_mutable<ON_3dmObjectAttributes>(attributes),
            values::as<ON_3dmObjectAttributes>(parent_attributes),
            values::as<ON_Layer>(parent_layer));
    });
}

extern "C" rhino_status rhino_attributes_markup_id_set(void* attributes, rhino_uuid markup_id) noexcept {
    return values::boundary([attributes, markup_id] {
        return as_mutable<ON_3dmObjectAttributes>(attributes).transform([markup_id](ON_3dmObjectAttributes& target) { target.SetMarkupId(std::bit_cast<ON_UUID>(markup_id)); });
    });
}

// --- [LINETYPES]

namespace {

auto set_linetype_taper(ON_Linetype& target, std::span<const rhino_point2d> points) -> std::expected<void, values::Rhino_error> {
    const auto remove = [&target] -> std::expected<void, values::Rhino_error> {
        target.RemoveTaper();
        return {};
    };
    const auto apply = [&target, points] {
        return values::simple_array_of(points, [](const rhino_point2d& point) static { return ON_2dPoint{point.x, point.y}; }).and_then([&target](const ON_SimpleArray<ON_2dPoint>& taper) {
            return values::require(std::ranges::all_of(taper, &ON_2dPoint::IsValid), values::Rhino_error::invalid).and_then([&] {
                return values::require(target.SetTaper(taper), values::Rhino_error::declined);
            });
        });
    };
    return points.empty() ? remove() : apply();
}

auto read_linetype_shapes(const ON_Linetype& target, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<const ON_LinetypeShape*> found;
    const auto count = static_cast<std::size_t>(std::max(0, target.GetLinetypeShapes(found)));
    std::vector<rhino_linetype_shape> rows;
    std::vector<std::unique_ptr<ON_Geometry>> copies;
    rows.reserve(count);
    copies.reserve(count);
    return each(found, [&](const auto& slot) {
        return values::present(slot, values::Rhino_error::failed).and_then([&](const ON_LinetypeShape& shape) {
            return values::present(shape.Geometry(), values::Rhino_error::failed)
                .and_then([](const ON_Geometry& geometry) static { return values::adopt(std::unique_ptr<ON_Geometry>{geometry.Duplicate()}, values::Rhino_error::out_of_memory); })
                .transform([&](std::unique_ptr<ON_Geometry> copy) {
                    rows.push_back({.local_offset = shape.LocalOffset()});
                    copies.push_back(std::move(copy));
                });
        });
    }).and_then([&] { return values::deliver(receiver, rows, std::span{copies}); });
}

}

extern "C" rhino_status rhino_linetype_taper_set(void* linetype, const rhino_point2d* _Nullable points, size_t count) noexcept {
    return values::boundary([linetype, points, count] { return values::build_from(set_linetype_taper, as_mutable<ON_Linetype>(linetype), values::elements_of(points, count)); });
}

extern "C" rhino_status rhino_linetype_shapes_read(const void* linetype, rhino_rows shapes) noexcept {
    return values::boundary(
        [linetype](const rhino_rows& receiver) { return values::as<ON_Linetype>(linetype).and_then([&receiver](const ON_Linetype& target) { return read_linetype_shapes(target, receiver); }); },
        values::receiver_of(shapes));
}
}
