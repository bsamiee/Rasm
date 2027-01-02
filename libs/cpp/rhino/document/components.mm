#include "components.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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
#include <type_traits>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/text.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::find;
using data::outcomes::fold;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::document {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Digest {
    ON_SHA1 hashed{};

    auto bytes(this Digest self, std::span<const std::byte> held) -> Digest {
        self.hashed.AccumulateBytes(held.data(), held.size());
        return self;
    }

    auto rows(this const Digest& self, std::ranges::input_range auto&& held) -> Digest {
        return std::ranges::fold_left(held, self, [](const Digest& digest, const auto& row) static { return digest << row; });
    }

    auto unordered(this const Digest& self, std::ranges::input_range auto&& held) -> Digest {
        auto hashes = held | std::views::transform([](const auto& row) static { return std::to_array((Digest{} << row).hashed.Hash().m_digest); }) | std::ranges::to<std::vector>();
        std::ranges::sort(hashes);
        return std::ranges::fold_left(hashes, self << hashes.size(), [](const Digest& digest, const auto& hash) static { return digest.bytes(std::as_bytes(std::span{hash})); });
    }

    auto written(this const Digest& self, std::predicate<ON_BinaryArchive&> auto write) -> Digest {
        return values::with_archive([&write](ON_BinaryArchive& archive) { return require(std::invoke(write, archive), values::Rhino_error::failed); },
            [&self](std::span<const std::uint8_t> held) { return std::expected<Digest, values::Rhino_error>{self.bytes(std::as_bytes(held))}; })
            .value_or(self << false);
    }

    auto user_content(this const Digest& self, const ON_Object& object) -> Digest {
        const auto texts = borrowed(ON_UserStringList::FromObject(&object)) | std::views::transform(&ON_UserStringList::m_e) | std::views::join;
        const auto archived = [](const ON_UserData& entry) static { return ON_UserStringList::Cast(&entry) == nullptr && entry.Archive(); };
        return self.unordered(texts).unordered(values::linked(borrowed(object.FirstUserData()), std::mem_fn(&ON_UserData::Next)) | std::views::filter(archived));
    }

    // --- [SCALARS]

    template <typename Value>
        requires(std::integral<Value> || std::is_enum_v<Value>)
    auto operator<<(Value value) const -> Digest {
        return bytes(std::as_bytes(std::span{&value, 1U}));
    }

    auto operator<<(this Digest self, double value) -> Digest {
        self.hashed.AccumulateDouble(std::isnan(value) ? std::numeric_limits<double>::quiet_NaN() : value);
        return self;
    }

    auto operator<<(this Digest self, const ON_UUID& id) -> Digest {
        self.hashed.AccumulateId(id);
        return self;
    }

    auto operator<<(const ON_Color& color) const -> Digest { return *this << static_cast<unsigned int>(color); }

    auto operator<<(const ON_wString& text) const -> Digest {
        Digest counted = *this << text.UnsignedLength();
        counted.hashed.AccumulateString(text);
        return counted;
    }

    auto operator<<(const ON_UserString& entry) const -> Digest { return *this << entry.m_key << entry.m_string_value; }

    // --- [GEOMETRY]

    auto operator<<(const One_of<ON_2dPoint, ON_2dVector> auto& pair) const -> Digest { return *this << pair.x << pair.y; }

    auto operator<<(const One_of<ON_3dPoint, ON_3dVector> auto& triple) const -> Digest { return *this << triple.x << triple.y << triple.z; }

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
        const Digest head = *this << entry.m_userdata_uuid << entry.m_application_uuid << entry.UserDataClassUuid() << entry.m_userdata_xform;
        const auto xml = borrowed(dynamic_cast<const ON_XMLUserData*>(&entry));
        return xml ? head << xml->XMLRootForRead().DataCRC(0U, true) : head.written([&entry](ON_BinaryArchive& archive) { return entry.Write(archive); });
    }

    auto operator<<(const ON_Geometry& geometry) const -> Digest {
        return written([&geometry](ON_BinaryArchive& archive) { return archive.WriteObject(geometry); });
    }

    // --- [STYLES]

    auto operator<<(const ON_LinetypeSegment& segment) const -> Digest { return *this << segment.m_length << segment.m_seg_type; }

    auto operator<<(const ON_LinetypeShape& shape) const -> Digest { return *this << shape.LocalOffset() << borrowed(shape.Geometry()); }

    auto operator<<(const ON_Linetype& linetype) const -> Digest {
        const auto taper =
            borrowed(linetype.TaperPoints()).transform([](const ON_SimpleArray<ON_2dPoint>& points) static -> std::span<const ON_2dPoint> { return points; }).value_or(std::span<const ON_2dPoint>{});
        const int count = linetype.LinetypeShapeCount();
        const Digest profiled = *this << linetype.Name() << linetype.LineCapStyle() << linetype.LineJoinStyle() << linetype.Width() << linetype.WidthUnits() << linetype.AlwaysModelDistances()
                                      << linetype.Segments() << taper << count;
        const auto with_shapes = [&linetype, &profiled] {
            ON_SimpleArray<const ON_LinetypeShape*> shapes;
            linetype.GetLinetypeShapes(shapes);
            const Digest spaced = profiled << linetype.ShapeSpacing() << linetype.ShapeGap() << linetype.ShapeLocalOffset();
            return spaced.rows(shapes | std::views::transform([](const ON_LinetypeShape* shape) static { return borrowed(shape); }) | std::views::join);
        };
        return (count > 0 ? with_shapes() : profiled).user_content(linetype);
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

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HASHES]

namespace {

auto hash_of(const ON_Object& object) -> std::expected<rhino_sha1, values::Rhino_error> {
    static_assert(sizeof(rhino_sha1) == sizeof(ON_SHA1_Hash::m_digest));
    const Digest identified = Digest{} << borrowed(ON_ModelComponent::Cast(&object)).transform([](const ON_ModelComponent& component) static { return component.Id(); }).value_or(ON_nil_uuid);
    const auto hash = [&identified](
                          const auto& held) -> std::expected<rhino_sha1, values::Rhino_error> { return std::bit_cast<rhino_sha1>(std::to_array((identified << held).hashed.Hash().m_digest)); };
    return values::visit_object<ON_3dmObjectAttributes, ON_DimStyle, ON_HatchPattern, ON_Linetype, ON_SectionStyle>(object, hash, values::Rhino_error::mismatched);
}

}

extern "C" rhino_status rhino_component_hash_read(const ON_Object* component, rhino_sha1* hash) noexcept { return values::boundary(borrowed(hash), hash_of, borrowed(component)); }

// --- [ATTRIBUTES]

namespace {

auto is_display_mode(const ON_DisplayMaterialRef& ref) -> bool { return ref.m_display_material_id != ON_DisplayMaterialRef::m_invisible_in_detail_id; }

auto display_modes_of(std::span<const ON_3dmObjectAttributes* const> attributes) -> std::expected<std::vector<rhino_display_mode_override>, values::Rhino_error> {
    const auto modes = [](const auto& indexed) static {
        const auto& [index, lent] = indexed;
        return lent->m_dmref | std::views::filter(is_display_mode) | std::views::transform([index](const ON_DisplayMaterialRef& ref) {
            return rhino_display_mode_override{
                .attributes = static_cast<std::uint32_t>(index), .viewport = std::bit_cast<rhino_uuid>(ref.m_viewport_id), .mode = std::bit_cast<rhino_uuid>(ref.m_display_material_id)
            };
        });
    };
    return require(!std::ranges::contains(attributes, nullptr), values::Rhino_error::invalid).transform([&] {
        return attributes | std::views::enumerate | std::views::transform(modes) | std::views::join | std::ranges::to<std::vector>();
    });
}

auto set_display_mode(ON_3dmObjectAttributes& attributes, const rhino_display_mode_override& stated) -> std::expected<void, values::Rhino_error> {
    ON_DisplayMaterialRef entry;
    entry.m_viewport_id = std::bit_cast<ON_UUID>(stated.viewport);
    entry.m_display_material_id = std::bit_cast<ON_UUID>(stated.mode);
    const auto erase = [&] -> std::expected<void, values::Rhino_error> {
        auto& refs = attributes.m_dmref;
        const auto removed = std::ranges::remove_if(refs, [&entry](const ON_DisplayMaterialRef& ref) { return is_display_mode(ref) && ref.m_viewport_id == entry.m_viewport_id; });
        refs.SetCount(refs.Count() - static_cast<int>(removed.size()));
        return {};
    };
    return ON_UuidIsNil(entry.m_display_material_id) ? erase() : require(is_display_mode(entry), values::Rhino_error::invalid).and_then([&] {
        return require(attributes.AddDisplayMaterialRef(entry) || std::ranges::contains(attributes.m_dmref, entry), values::Rhino_error::declined);
    });
}

auto move_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::int32_t position) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_DECAL_CRC> order;
    decals.GetDecalCRCs(order);
    const auto found = std::ranges::find(order, crc);
    return require(found != order.end(), values::Rhino_error::missing)
        .and_then([&] { return require(std::ranges::find(std::next(found), order.end(), crc) == order.end(), values::Rhino_error::mismatched); })
        .and_then([&] { return require(position >= 0 && position < order.Count(), values::Rhino_error::out_of_range); })
        .and_then([&] {
            const auto held = std::ranges::distance(order.begin(), found);
            const auto anchor = position == 0 || position == held ? ON_NIL_DECAL_CRC : order[position > held ? position : position - 1];
            return require(anchor == ON_NIL_DECAL_CRC || std::ranges::count(order, anchor) == 1, values::Rhino_error::mismatched).and_then([&] {
                return require(position == held || decals.MoveDecalAfter(crc, anchor), values::Rhino_error::declined);
            });
        });
}

auto edit_attributes(ON_3dmObjectAttributes& attributes, const rhino_attributes_edit& edit) -> std::expected<std::uint32_t, values::Rhino_error> {
    const auto& data = edit.data;
    const auto done = [] static -> std::uint32_t { return ON_NIL_DECAL_CRC; };
    const auto decals = [&attributes](auto change) {
        ON_DecalObjectAttributesWrapper held{attributes};
        return std::invoke(change, held).transform([&attributes](std::uint32_t crc) {
            attributes.UserDataChanged(ON_3dmObjectAttributes::UserDataType::Decals);
            return crc;
        });
    };
    const auto modified = [&](std::invocable<ON_Decal&> auto modify) {
        return decals([&](ON_DecalObjectAttributesWrapper& held) {
            const std::unique_ptr<ON_Decal> current{held.NewDecalForWrite(edit.decal_crc)};
            return present(current.get(), values::Rhino_error::missing).transform([&modify](ON_Decal& decal) {
                std::invoke(modify, decal);
                return static_cast<std::uint32_t>(decal.DecalCRC());
            });
        });
    };
    return values::visit_enumerator(edit.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_restore_frames>) {
                return present(data.frames, values::Rhino_error::invalid).and_then([&](const rhino_attribute_frames& frames) {
                    const auto outward = std::bit_cast<ON_Xform>(frames.outward);
                    const auto inward = std::bit_cast<ON_Xform>(frames.inward);
                    const auto restore = [&](ON_UserData& entry) {
                        const auto prior = borrowed(frames.origin).and_then([&](const ON_3dmObjectAttributes& origin) { return borrowed(origin.GetUserData(entry.m_userdata_uuid)); });
                        const auto& original = prior ? prior->m_userdata_xform : ON_Xform::IdentityTransformation;
                        std::ranges::replace(std::span{&entry.m_userdata_xform, 1UZ}, inward * (outward * original), original);
                    };
                    return require(outward.IsValid() && inward.IsValid(), values::Rhino_error::invalid).transform([&] {
                        std::ranges::for_each(values::linked(borrowed(attributes.FirstUserData()), std::mem_fn(&ON_UserData::Next)), restore);
                        return done();
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_decal_update>) {
                return present(data.decal, values::Rhino_error::invalid).and_then([&](const ON_Decal& decal) {
                    return decals([&, next = static_cast<std::uint32_t>(decal.DecalCRC())](ON_DecalObjectAttributesWrapper& held) {
                        return require(held.UpdateDecal(edit.decal_crc, decal), values::Rhino_error::declined).transform([next] { return next; });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_decal_transform>) {
                return values::check(std::bit_cast<ON_Xform>(data.transform)).and_then([&](const ON_Xform& by) { return modified([&by](ON_Decal& decal) { decal.ApplyTransformation(by); }); });
            },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_decal_show>) { return modified([&data](ON_Decal& decal) { decal.SetIsVisible(data.visible); }); },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_decal_order>) {
                return decals([&](ON_DecalObjectAttributesWrapper& held) { return move_decal(held, edit.decal_crc, data.position).transform([&edit] { return edit.decal_crc; }); });
            },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_decal_cull>) {
                return decals([&done](ON_DecalObjectAttributesWrapper& held) { return require(held.CullIdenticalDecals(), values::Rhino_error::declined).transform(done); });
            },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_display_mode>) { return set_display_mode(attributes, data.display_mode).transform(done); },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_parental_control>) {
                const auto& [parent, parent_layer, limits, _] = data.parental_control;
                return build_from([&](const ON_3dmObjectAttributes& above, const ON_Layer& layer) { attributes.ApplyParentalControl(above, layer, limits); },
                    present(parent, values::Rhino_error::invalid),
                    present(parent_layer, values::Rhino_error::invalid))
                    .transform(done);
            },
            [&](magic_enum::enum_constant<rhino_attributes_edit_kind_markup>) -> std::expected<std::uint32_t, values::Rhino_error> {
                attributes.SetMarkupId(std::bit_cast<ON_UUID>(data.markup));
                return done();
            }
        });
}

}

extern "C" rhino_status rhino_attributes_display_modes_read(const ON_3dmObjectAttributes* _Nonnull const* _Nullable attributes, size_t count, rhino_rows overrides) noexcept {
    return values::boundary(overrides,
        [attributes, count] { return values::bounded_count<std::uint32_t>(count).and_then([&](std::uint32_t) { return values::elements_of(attributes, count); }).and_then(display_modes_of); });
}

extern "C" rhino_status rhino_attributes_edit_apply(ON_3dmObjectAttributes* attributes, const rhino_attributes_edit* edit, uint32_t* decal_crc) noexcept {
    return values::boundary(borrowed(decal_crc), edit_attributes, borrowed(attributes), borrowed(edit));
}

// --- [LINETYPES]

namespace {

auto set_linetype_taper(ON_Linetype& target, std::span<const rhino_point2d> points) -> std::expected<void, values::Rhino_error> {
    const auto remove = [&target] -> std::expected<void, values::Rhino_error> {
        target.RemoveTaper();
        return {};
    };
    const auto point_of = [](const rhino_point2d& point) static { return values::check(std::bit_cast<ON_2dPoint>(point)); };
    return points.empty()
               ? remove()
               : values::simple_array_of(points, point_of).and_then([&target](const ON_SimpleArray<ON_2dPoint>& taper) { return require(target.SetTaper(taper), values::Rhino_error::declined); });
}

auto shapes_of(const ON_Linetype& linetype) -> std::expected<values::Geometry_rows<double>, values::Rhino_error> {
    ON_SimpleArray<const ON_LinetypeShape*> found;
    linetype.GetLinetypeShapes(found);
    return traverse(found, [](const ON_LinetypeShape* slot) static {
        return present(slot == nullptr ? nullptr : slot->Geometry(), values::Rhino_error::failed).and_then([](const ON_Geometry& geometry) static {
            return values::adopt(std::unique_ptr<ON_Geometry>{geometry.Duplicate()}, values::Rhino_error::out_of_memory);
        });
    }).transform([&found](auto copies) {
        return values::Geometry_rows<double>{.rows = found | std::views::transform(&ON_LinetypeShape::LocalOffset) | std::ranges::to<std::vector>(), .geometry = std::move(copies)};
    });
}

}

extern "C" rhino_status rhino_linetype_taper_set(ON_Linetype* linetype, const rhino_point2d* _Nullable points, size_t count) noexcept {
    return values::boundary([points, count](ON_Linetype& target) { return values::elements_of(points, count).and_then(std::bind_front(set_linetype_taper, std::ref(target))); }, borrowed(linetype));
}

extern "C" rhino_status rhino_linetype_shapes_read(const ON_Linetype* linetype, rhino_rows offsets) noexcept { return values::boundary(offsets, shapes_of, borrowed(linetype)); }

// --- [LAYERS]

extern "C" rhino_status rhino_layer_viewports_set(const ON_Layer* source, ON_Layer* _Nullable destination, uint32_t* crc) noexcept {
    return values::boundary(
        borrowed(crc),
        [target = borrowed(destination == source ? nullptr : destination)](const ON_Layer& layer) {
            const auto fingerprint = layer.PerViewportSettingsCRC();
            const auto copy = [&layer](ON_Layer& detached) {
                const auto transfer = [](const ON_Layer& from, ON_Layer& to) static { return to.CopyPerViewportSettings(from, ON_nil_uuid, ON_Layer::per_viewport_all_settings); };
                ON_Layer previous;
                const bool replacing = layer.HasPerViewportSettings(ON_nil_uuid);
                const bool preserve = detached.HasPerViewportSettings(ON_nil_uuid);
                return require(!preserve || transfer(detached, previous), values::Rhino_error::declined).and_then([&] {
                    auto restore = boost::scope::make_scope_exit([&] noexcept {
                        values::contain([&] {
                            detached.DeletePerViewportSettings(ON_nil_uuid);
                            return !preserve || transfer(previous, detached);
                        });
                    });
                    detached.DeletePerViewportSettings(ON_nil_uuid);
                    return require(!replacing || transfer(layer, detached), values::Rhino_error::declined).transform([&] { restore.set_active(false); });
                });
            };
            return data::outcomes::each(target, copy).transform([fingerprint] { return fingerprint; });
        },
        borrowed(source));
}

// --- [BLOCKS]

namespace {

auto builtin_linetype(int index) -> std::optional<const ON_Linetype&> {
    static constexpr std::array builtins{
        &ON_Linetype::Continuous,
        &ON_Linetype::ByLayer,
        &ON_Linetype::ByParent,
        &ON_Linetype::Hidden,
        &ON_Linetype::Dashed,
        &ON_Linetype::DashDot,
        &ON_Linetype::Center,
        &ON_Linetype::Border,
        &ON_Linetype::Dots
    };
    return find(builtins, [index](const ON_Linetype* item) { return item->Index() == index; }).transform([](const ON_Linetype* item) static -> const ON_Linetype& { return *item; });
}

auto settings_of(const CRhinoDoc& doc, const ON_Layer& layer, values::Text_rows& texts) -> std::expected<rhino_layer_settings, values::Rhino_error> {
    const bool has_plot = layer.m_plot_color != ON_Color::UnsetColor;
    const auto material = values::live_row<&CRhinoMaterialTable::MaterialCount>(doc.m_material_table, layer.RenderMaterialIndex());
    const int index = layer.LinetypeIndex();
    const std::optional<const ON_Linetype&> linetype = index < 0 ? builtin_linetype(index) : values::live_row<&CRhinoLinetypeTable::LinetypeCount>(doc.m_linetype_table, index);
    const auto section = borrowed(layer.CustomSectionStyle()).or_else([&] -> std::optional<const ON_SectionStyle&> {
        return borrowed(layer.SectionStyleIndex() < 0 ? nullptr : doc.SectionStyleTable().SectionStyleFromIndex(layer.SectionStyleIndex(), false));
    });
    return build_from(
        [&](rhino_text line_name, rhino_text section_name) {
            return rhino_layer_settings{
                .color = {.argb = values::argb_of(layer.Color())},
                .plot_color = has_plot ? rhino_color{.argb = values::argb_of(layer.m_plot_color)} : rhino_color{},
                .plot_weight_mm = layer.PlotWeight(),
                .render_material_id = std::bit_cast<rhino_uuid>(material ? material->RdkMaterialInstanceId() : ON_nil_uuid),
                .linetype_name = line_name,
                .section_style_name = section_name,
                .linetype_index = index,
                .visible = layer.IsVisible(),
                .locked = layer.IsLocked(),
                .model_visible = layer.ModelIsVisible(),
                .persistent_visibility = layer.PersistentVisibility(),
                .new_detail_on = layer.PerViewportIsVisibleInNewDetails(),
                .has_plot_color = has_plot,
                .reserved = {}
            };
        },
        texts.try_view(linetype, [](const ON_Linetype& held) static { return held.Name(); }),
        texts.try_view(section, [](const ON_SectionStyle& held) static { return held.Name(); }));
}

auto definition_index(const CRhinoInstanceDefinitionTable& table, rhino_uuid id) -> std::expected<int, values::Rhino_error> {
    const int found = table.FindInstanceDefinition(std::bit_cast<ON_UUID>(id));
    return found >= 0 ? std::expected<int, values::Rhino_error>{found} : std::unexpected{values::Rhino_error::missing};
}

auto linked_layers(const CRhinoDoc& doc, std::span<const rhino_uuid> path, rhino_uuid id, values::Text_rows& texts, std::int32_t& refused)
    -> std::expected<std::vector<rhino_linked_layer>, values::Rhino_error> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return present(table[index], values::Rhino_error::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto read = [&](const ON_ReferencedComponentSettings& settings) {
            auto paired = values::live_rows<&CRhinoLayerTable::LayerCount>(doc.m_layer_table) | std::views::transform([&settings](const ON_Layer& current) {
                return borrowed(settings.FindReferenceFileLayer(current.Id())).transform([&current](const ON_Layer& original) {
                    return std::pair<const ON_Layer&, const ON_Layer&>{original, current};
                });
            }) | std::views::join;
            return traverse(paired, [&](const auto& pair) {
                const auto& [original, current] = pair;
                return build_from(
                    [&current](const rhino_layer_settings& stored, const rhino_layer_settings& installed) {
                        return rhino_linked_layer{.id = std::bit_cast<rhino_uuid>(current.Id()), .reference_file = stored, .current = installed};
                    },
                    settings_of(doc, original, texts),
                    settings_of(doc, current, texts));
            });
        };
        const auto nested = [](const ON_ReferencedComponentSettings& parent, const rhino_uuid& child) static {
            return present(parent.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(child)), values::Rhino_error::missing);
        };
        const auto root = borrowed(definition.LinkedIdefReferenceComponentSettings());
        return !root && path.empty() ? std::expected<std::vector<rhino_linked_layer>, values::Rhino_error>{std::in_place}
                                     : present(root, values::Rhino_error::missing)
                                           .and_then([&](const ON_ReferencedComponentSettings& held) { return fold(path, std::cref(held), nested, values::naming(refused)); })
                                           .and_then(read);
    });
}

auto edit_definition(std::uint32_t document, rhino_uuid definition, const rhino_text& name, auto edit) {
    return values::open_document(document).and_then([&](CRhinoDoc& doc) {
        auto& table = doc.m_instance_definition_table;
        return build_from([&](int index, const std::optional<ON_wString>& kept) { return std::invoke(edit, table, index, kept ? kept->Array() : nullptr); },
            definition_index(table, definition),
            values::optional_text(name));
    });
}

}

extern "C" rhino_status rhino_block_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers, int32_t* refused) noexcept {
    return values::boundary(
        layers,
        [=](values::Text_rows& texts, std::int32_t& named) {
            return build_from(std::bind_back(linked_layers, definition, std::ref(texts), std::ref(named)), values::document_of(document), values::elements_of(nested, count));
        },
        values::cleared(refused, -1));
}

extern "C" rhino_status rhino_block_promote(uint32_t document, rhino_uuid definition, rhino_text name) noexcept {
    return values::boundary([=] {
        return edit_definition(document, definition, name, [](CRhinoInstanceDefinitionTable& table, int index, const wchar_t* _Nullable kept) static {
            return require(table.PromoteTenuousInstanceDefinition(index, kept), values::Rhino_error::declined);
        });
    });
}

extern "C" rhino_status rhino_block_linked_copy(uint32_t document, rhino_uuid definition, rhino_text name, bool update, rhino_uuid* copy) noexcept {
    return values::boundary(borrowed(copy), [=] {
        return edit_definition(document, definition, name, [document, update](CRhinoInstanceDefinitionTable& table, int index, const wchar_t* _Nullable stated) {
            const int created = table.CopyLinkedReferenceStyleBlockDefinition(index, stated, update);
            return require(created >= 0, values::Rhino_error::declined).and_then([document] { return values::open_document(document); }).and_then([created](const CRhinoDoc& live) {
                const auto* const made = live.m_instance_definition_table[created];
                return present(made != nullptr && made->Index() == created && !made->IsDeleted() ? made : nullptr, values::Rhino_error::missing)
                    .transform([](const CRhinoInstanceDefinition& block) static { return std::bit_cast<rhino_uuid>(block.Id()); });
            });
        });
    });
}

extern "C" rhino_status rhino_block_cyclic_purge(uint32_t document, int32_t* purged) noexcept {
    return values::boundary(borrowed(purged),
        [document] { return values::open_document(document).and_then([](CRhinoDoc& found) static { return values::bounded_count<std::int32_t>(found.PurgeCyclicInstanceReferences()); }); });
}

}
