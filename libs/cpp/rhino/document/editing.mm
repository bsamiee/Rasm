#include "rhino/document/editing.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>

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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t entry_seed{0x9E3779B9U};
constexpr std::uint8_t absent_tag{0U};
constexpr std::uint8_t present_tag{1U};

// --- [MODELS] --------------------------------------------------------------------------

struct Unordered_digest {
    std::uint64_t count{};
    std::uint32_t xor_hash{};
    std::uint32_t sum_hash{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRC]

auto crc_bytes(std::uint32_t crc, std::span<const std::byte> bytes) -> std::uint32_t {
    return bytes.empty() ? crc : ON_CRC32(crc, bytes.size(), bytes.data());
}

auto crc_bool(std::uint32_t crc, bool value) -> std::uint32_t {
    const std::uint8_t byte{value ? present_tag : absent_tag};
    return ON_CRC32(crc, sizeof(byte), &byte);
}

template <std::integral Value>
    requires(!std::same_as<Value, bool>)
auto crc_int(std::uint32_t crc, Value value) -> std::uint32_t {
    return ON_CRC32(crc, sizeof(value), &value);
}

template <typename Enum>
    requires std::is_enum_v<Enum>
auto crc_enum(std::uint32_t crc, Enum value) -> std::uint32_t {
    return crc_int(crc, std::to_underlying(value));
}

auto crc_double(std::uint32_t crc, double value) -> std::uint32_t {
    constexpr std::uint64_t negative_zero{0x8000000000000000ULL};
    const std::uint64_t bits = std::isnan(value) ? std::bit_cast<std::uint64_t>(std::numeric_limits<double>::quiet_NaN()) : std::bit_cast<std::uint64_t>(value);
    return crc_int(crc, bits == negative_zero ? 0ULL : bits);
}

auto crc_uuid(std::uint32_t crc, const ON_UUID& id) -> std::uint32_t {
    const auto bytes = std::bit_cast<std::array<std::uint8_t, sizeof(ON_UUID)>>(id);
    return ON_CRC32(crc, bytes.size(), bytes.data());
}

auto crc_color(std::uint32_t crc, const ON_Color& color) -> std::uint32_t { return crc_int(crc, static_cast<std::uint32_t>(static_cast<unsigned int>(color))); }

auto crc_text(std::uint32_t crc, const ON_wString& text) -> std::uint32_t { return text.DataCRC(crc_int(crc, text.UnsignedLength())); }

auto crc_point(std::uint32_t crc, const ON_3dPoint& point) -> std::uint32_t { return crc_double(crc_double(crc_double(crc, point.x), point.y), point.z); }

auto crc_point2d(std::uint32_t crc, const ON_2dPoint& point) -> std::uint32_t { return crc_double(crc_double(crc, point.x), point.y); }

auto crc_vector(std::uint32_t crc, const ON_3dVector& vector) -> std::uint32_t { return crc_double(crc_double(crc_double(crc, vector.x), vector.y), vector.z); }

auto crc_vector2d(std::uint32_t crc, const ON_2dVector& vector) -> std::uint32_t { return crc_double(crc_double(crc, vector.x), vector.y); }

auto crc_plane(std::uint32_t crc, const ON_Plane& plane) -> std::uint32_t {
    return crc_vector(crc_vector(crc_vector(crc_point(crc, plane.origin), plane.xaxis), plane.yaxis), plane.zaxis);
}

auto crc_xform(std::uint32_t crc, const ON_Xform& xform) -> std::uint32_t {
    return std::ranges::fold_left(std::span{xform.m_xform} | std::views::join, crc, crc_double);
}

auto mix_unordered(std::uint32_t crc, const Unordered_digest& digest) -> std::uint32_t {
    return crc_int(crc_int(crc_int(crc, digest.count), digest.xor_hash), digest.sum_hash);
}

auto accumulate_unordered(Unordered_digest held, std::uint32_t hash) noexcept -> Unordered_digest {
    return {.count = held.count + 1U, .xor_hash = held.xor_hash ^ hash, .sum_hash = held.sum_hash + hash};
}

// --- [USER_DATA]

auto archived_user_data(const ON_UserData& entry) -> bool { return ON_UserStringList::Cast(&entry) == nullptr && entry.Archive(); }

auto user_strings_of(const ON_Object& object [[clang::lifetimebound]]) -> std::span<const ON_UserString> {
    return values::borrowed(ON_UserStringList::FromObject(&object))
        .transform([](const ON_UserStringList& list) static -> std::span<const ON_UserString> { return list.m_e; })
        .value_or(std::span<const ON_UserString>{});
}

auto user_strings_same(const ON_Object& lhs, const ON_Object& rhs) -> bool {
    const auto left = user_strings_of(lhs);
    const auto right = user_strings_of(rhs);
    const auto contains = [](std::span<const ON_UserString> haystack, const ON_UserString& needle) static {
        return std::ranges::any_of(haystack, [&needle](const ON_UserString& candidate) {
            return values::view_of(candidate.m_key) == values::view_of(needle.m_key) && values::view_of(candidate.m_string_value) == values::view_of(needle.m_string_value);
        });
    };
    return left.size() == right.size() && std::ranges::all_of(left, [&](const ON_UserString& entry) { return contains(right, entry); })
           && std::ranges::all_of(right, [&](const ON_UserString& entry) { return contains(left, entry); });
}

auto crc_user_strings(std::uint32_t crc, const ON_Object& object) -> std::uint32_t {
    const auto digest = std::ranges::fold_left(user_strings_of(object), Unordered_digest{}, [](Unordered_digest held, const ON_UserString& entry) static {
        return accumulate_unordered(held, crc_text(crc_text(entry_seed, entry.m_key), entry.m_string_value));
    });
    return mix_unordered(crc, digest);
}

auto unknown_bytes_of(const ON_UnknownUserData& unknown [[clang::lifetimebound]]) -> std::span<const std::byte> {
    return values::bytes_of(unknown.m_buffer, static_cast<std::size_t>(std::max(0, unknown.m_sizeof_buffer))).value_or(std::span<const std::byte>{});
}

auto user_data_entry_same(const ON_UserData& lhs, const ON_UserData& rhs) -> bool {
    const bool header = ON_UuidCompare(lhs.m_userdata_uuid, rhs.m_userdata_uuid) == 0 && ON_UuidCompare(lhs.m_application_uuid, rhs.m_application_uuid) == 0
                        && lhs.m_userdata_xform == rhs.m_userdata_xform;
    return header
           && values::borrowed(dynamic_cast<const ON_XMLUserData*>(&lhs))
                  .transform([&rhs](const ON_XMLUserData& left_xml) {
                      return values::borrowed(dynamic_cast<const ON_XMLUserData*>(&rhs))
                          .transform([&left_xml](const ON_XMLUserData& right_xml) { return left_xml.XMLRootForRead().DataCRC(0U, true) == right_xml.XMLRootForRead().DataCRC(0U, true); })
                          .value_or(false);
                  })
                  .or_else([&] {
                      return values::borrowed(ON_UnknownUserData::Cast(&lhs)).transform([&rhs](const ON_UnknownUserData& left_unknown) {
                          return values::borrowed(ON_UnknownUserData::Cast(&rhs))
                              .transform([&left_unknown](const ON_UnknownUserData& right_unknown) {
                                  return ON_UuidCompare(left_unknown.m_unknownclass_uuid, right_unknown.m_unknownclass_uuid) == 0
                                         && left_unknown.m_sizeof_buffer == right_unknown.m_sizeof_buffer
                                         && std::ranges::equal(unknown_bytes_of(left_unknown), unknown_bytes_of(right_unknown));
                              })
                              .value_or(false);
                      });
                  })
                  .or_else([&] -> std::optional<bool> {
                      return dynamic_cast<const ON_XMLUserData*>(&rhs) == nullptr && ON_UnknownUserData::Cast(&rhs) == nullptr && lhs.ClassId() == rhs.ClassId()
                             && lhs.DataCRC(0U) == rhs.DataCRC(0U);
                  })
                  .value_or(false);
}

auto user_data_same(const ON_Object& lhs, const ON_Object& rhs) -> bool {
    auto left = user_data_of(lhs) | std::views::filter(archived_user_data);
    auto right = user_data_of(rhs) | std::views::filter(archived_user_data);
    return std::ranges::distance(left) == std::ranges::distance(right)
           && std::ranges::all_of(left, [&left, &right](const ON_UserData& entry) {
                  const auto same = [&entry](const ON_UserData& candidate) { return user_data_entry_same(entry, candidate); };
                  return std::ranges::count_if(left, same) == std::ranges::count_if(right, same);
              });
}

auto crc_user_data_entry(const ON_UserData& entry) -> std::uint32_t {
    const std::uint32_t head = crc_xform(crc_uuid(crc_uuid(entry_seed, entry.m_userdata_uuid), entry.m_application_uuid), entry.m_userdata_xform);
    return values::borrowed(dynamic_cast<const ON_XMLUserData*>(&entry))
        .transform([head](const ON_XMLUserData& xml) { return xml.XMLRootForRead().DataCRC(head, true); })
        .or_else([&] {
            return values::borrowed(ON_UnknownUserData::Cast(&entry)).transform([head](const ON_UnknownUserData& unknown) {
                return crc_bytes(crc_int(crc_uuid(head, unknown.m_unknownclass_uuid), unknown.m_sizeof_buffer), unknown_bytes_of(unknown));
            });
        })
        .or_else([&] -> std::optional<std::uint32_t> { return crc_int(crc_uuid(head, entry.UserDataClassUuid()), entry.DataCRC(0U)); })
        .value_or(head);
}

auto crc_user_data(std::uint32_t crc, const ON_Object& object) -> std::uint32_t {
    const auto digest = std::ranges::fold_left(user_data_of(object) | std::views::filter(archived_user_data), Unordered_digest{},
        [](Unordered_digest held, const ON_UserData& entry) static { return accumulate_unordered(held, crc_user_data_entry(entry)); });
    return mix_unordered(crc, digest);
}

// --- [STYLES]

auto crc_linetype(std::uint32_t crc, const ON_Linetype& linetype) -> std::uint32_t {
    const std::uint32_t head = crc_bool(
        crc_enum(
            crc_double(crc_enum(crc_enum(crc_text(crc, linetype.Name()), linetype.LineCapStyle()), linetype.LineJoinStyle()), linetype.Width()),
            linetype.WidthUnits()),
        linetype.AlwaysModelDistances());
    const auto& segments = linetype.Segments();
    const std::uint32_t segmented = std::ranges::fold_left(segments, crc_int(head, segments.UnsignedCount()),
        [](std::uint32_t held, const ON_LinetypeSegment& segment) static { return crc_enum(crc_double(held, segment.m_length), segment.m_seg_type); });
    const std::uint32_t tapered = values::borrowed(linetype.TaperPoints())
        .transform([segmented](const ON_SimpleArray<ON_2dPoint>& points) {
            return std::ranges::fold_left(points, crc_int(segmented, points.UnsignedCount()), crc_point2d);
        })
        .value_or(crc_int(segmented, 0U));
    const int shape_count = linetype.LinetypeShapeCount();
    const std::uint32_t shaped = crc_vector2d(crc_double(crc_double(crc_int(tapered, shape_count), linetype.ShapeSpacing()), linetype.ShapeGap()), linetype.ShapeLocalOffset());
    const auto hash_shapes = [&linetype](std::uint32_t seed) {
        const ON_BoundingBox bounds = linetype.ShapeBounds();
        const std::uint32_t bounded = crc_point(crc_point(seed, bounds.m_min), bounds.m_max);
        ON_SimpleArray<const ON_LinetypeShape*> shapes;
        linetype.GetLinetypeShapes(shapes);
        return std::ranges::fold_left(shapes, bounded, [](std::uint32_t held, const ON_LinetypeShape* shape) static {
            return values::borrowed(shape)
                .transform([held](const ON_LinetypeShape& entry) {
                    const std::uint32_t offset = crc_double(held, entry.LocalOffset());
                    return values::borrowed(entry.Geometry()).transform([offset](const ON_Geometry& geometry) { return geometry.DataCRC(offset); }).value_or(offset);
                })
                .value_or(held);
        });
    };
    return shape_count <= 0 ? shaped : hash_shapes(shaped);
}

auto crc_section_style(std::uint32_t crc, const ON_SectionStyle& style) -> std::uint32_t {
    const std::uint32_t head = crc_int(
        crc_color(
            crc_color(
                crc_double(
                    crc_double(
                        crc_double(
                            crc_int(
                                crc_enum(
                                    crc_double(
                                        crc_double(
                                            crc_color(
                                                crc_color(
                                                    crc_bool(
                                                        crc_color(
                                                            crc_color(crc_enum(crc_text(crc, style.Name()), style.BackgroundFillMode()), style.BackgroundFillColor(false)),
                                                            style.BackgroundFillColor(true)),
                                                        style.BoundaryVisible()),
                                                    style.BoundaryColor(false)),
                                                style.BoundaryColor(true)),
                                            style.BoundaryWidthScale()),
                                        style.BoundaryPlotWeightMillimeters()),
                                    style.SectionFillRule()),
                                style.HatchIndex()),
                            style.HatchScale()),
                        style.HatchRotation()),
                    style.HatchPatternPlotWeightMillimeters()),
                style.HatchColor(false)),
            style.HatchColor(true)),
        style.BoundaryLinetypeIndex());
    return values::borrowed(style.BoundaryLinetype())
        .transform([head](const ON_Linetype& linetype) { return crc_linetype(crc_bool(head, true), linetype); })
        .value_or(crc_bool(head, false));
}

auto crc_rendering(std::uint32_t crc, const ON_ObjectRenderingAttributes& rendering) -> std::uint32_t {
    const std::uint32_t head = crc_bool(crc_bool(crc_bool(crc, rendering.m_bCastsShadows), rendering.m_bReceivesShadows), rendering.AdvancedTexturePreview());
    const std::uint32_t materials = std::ranges::fold_left(rendering.m_materials, crc_int(head, rendering.m_materials.UnsignedCount()),
        [](std::uint32_t held, const ON_MaterialRef& ref) static {
            return crc_int(
                crc_int(crc_int(crc_uuid(crc_uuid(crc_uuid(held, ref.m_plugin_id), ref.m_material_id), ref.m_material_backface_id), ref.m_material_source), ref.m_material_index),
                ref.m_material_backface_index);
        });
    return std::ranges::fold_left(rendering.m_mappings, crc_int(materials, rendering.m_mappings.UnsignedCount()),
        [](std::uint32_t held, const ON_MappingRef& ref) static {
            return std::ranges::fold_left(ref.m_mapping_channels, crc_int(crc_uuid(held, ref.m_plugin_id), ref.m_mapping_channels.UnsignedCount()),
                [](std::uint32_t channel_crc, const ON_MappingChannel& channel) static {
                    return crc_xform(crc_int(crc_int(crc_uuid(channel_crc, channel.m_mapping_id), channel.m_mapping_index), channel.m_mapping_channel_id), channel.m_object_xform);
                });
        });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attributes_crc(const ON_3dmObjectAttributes& attributes, std::uint32_t seed) -> std::uint32_t {
    const std::uint32_t core = crc_plane(
        crc_enum(
            crc_enum(
                crc_enum(
                    crc_enum(
                        crc_enum(
                            crc_enum(
                                crc_bool(
                                    crc_enum(
                                        crc_uuid(
                                            crc_int(
                                                crc_enum(
                                                    crc_double(
                                                        crc_int(
                                                            crc_color(
                                                                crc_color(
                                                                    crc_int(
                                                                        crc_int(
                                                                            crc_int(crc_text(crc_text(crc_uuid(seed, attributes.m_uuid), attributes.m_name), attributes.m_url),
                                                                                attributes.m_layer_index),
                                                                            attributes.m_linetype_index),
                                                                        attributes.m_material_index),
                                                                    attributes.m_color),
                                                                attributes.m_plot_color),
                                                            attributes.m_display_order),
                                                        attributes.m_plot_weight_mm),
                                                    attributes.m_object_decoration),
                                                attributes.m_wire_density),
                                            attributes.m_viewport_id),
                                        attributes.m_space),
                                    attributes.IsVisible()),
                                attributes.Mode()),
                            attributes.ColorSource()),
                        attributes.PlotColorSource()),
                    attributes.PlotWeightSource()),
                attributes.MaterialSource()),
            attributes.LinetypeSource()),
        attributes.ObjectFrame(ON_COMPONENT_INDEX{}));
    const auto groups = values::elements_of(attributes.GroupList(), static_cast<std::size_t>(std::max(0, attributes.GroupCount()))).value_or(std::span<const int>{});
    const std::uint32_t grouped = crc_bytes(crc_int(core, groups.size()), std::as_bytes(groups));
    const std::uint32_t display_refs = std::ranges::fold_left(attributes.m_dmref, crc_int(grouped, attributes.m_dmref.UnsignedCount()),
        [](std::uint32_t held, const ON_DisplayMaterialRef& ref) static { return crc_uuid(crc_uuid(held, ref.m_viewport_id), ref.m_display_material_id); });
    const std::uint32_t rendered = crc_rendering(display_refs, attributes.m_rendering_attributes);
    const std::uint32_t extras = crc_uuid(
        crc_enum(
            crc_bool(
                crc_double(
                    crc_enum(
                        crc_enum(
                            crc_color(
                                crc_color(
                                    crc_bool(
                                        crc_color(
                                            crc_color(
                                                crc_double(crc_int(crc_enum(rendered, attributes.SectionAttributesSource()), attributes.SectionStyleIndex()), attributes.LinetypePatternScale()),
                                                attributes.HatchBackgroundFillColor(false)),
                                            attributes.HatchBackgroundFillColor(true)),
                                        attributes.HatchBoundaryVisible()),
                                    attributes.HatchBoundaryColor(false)),
                                attributes.HatchBoundaryColor(true)),
                            attributes.HatchBoundaryColorSource(false)),
                        attributes.HatchBoundaryColorSource(true)),
                    attributes.HatchBoundaryPlotWeightMillimeters()),
                attributes.DetailBackgroundVisible()),
            attributes.ClippingPlaneLabelStyle()),
        attributes.MarkupId());
    const std::uint32_t sectioned = values::borrowed(attributes.CustomSectionStyle())
        .transform([extras](const ON_SectionStyle& style) { return crc_section_style(crc_bool(extras, true), style); })
        .value_or(crc_bool(extras, false));
    const std::uint32_t lined = values::borrowed(attributes.CustomLinetype())
        .transform([sectioned](const ON_Linetype& linetype) { return crc_linetype(crc_bool(sectioned, true), linetype); })
        .value_or(crc_bool(sectioned, false));
    bool active_overrides{};
    const ON_UuidList& overrides = attributes.GetActiveInViewportOverrides(active_overrides);
    const auto override_ids = values::elements_of(overrides.Array(), static_cast<std::size_t>(std::max(0, overrides.Count()))).value_or(std::span<const ON_UUID>{});
    const std::uint32_t viewport_crc = std::ranges::fold_left(override_ids, crc_int(crc_bool(lined, active_overrides), override_ids.size()), crc_uuid);
    const std::uint32_t mesh_enabled = crc_bool(viewport_crc, attributes.GetEnableCustomRenderMeshParameters());
    const std::uint32_t meshed = values::borrowed(attributes.CustomRenderMeshParameters())
        .transform([mesh_enabled](const ON_MeshParameters& parameters) { return parameters.DataCRC(crc_bool(mesh_enabled, true)); })
        .value_or(crc_bool(mesh_enabled, false));
    return crc_user_data(crc_user_strings(meshed, attributes), attributes);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rhino_undo_result* result) noexcept {
    return values::boundary(values::borrowed(result), [document, minimum, budget] {
        return values::require(std::in_range<int>(minimum), values::Rhino_error::out_of_range).and_then([=] {
            return document_at(document).transform([=](CRhinoDoc& found) {
                const int held = found.UndoRecordCount();
                found.CullUndoRecords(static_cast<int>(minimum), budget);
                return rhino_undo_result{.remaining_bytes = found.UndoRecordMemorySize(), .records_removed = held - found.UndoRecordCount(), .reserved = 0U};
            });
        });
    });
}

extern "C" rhino_status rhino_undo_stats_read(uint32_t document, rhino_undo_stats* stats) noexcept {
    return values::boundary(values::borrowed(stats), [document] {
        return document_at(document).transform([](const CRhinoDoc& found) static {
            return rhino_undo_stats{
                .memory_bytes = static_cast<std::uint64_t>(found.UndoRecordMemorySize()),
                .record_count = static_cast<std::uint32_t>(std::max(0, found.UndoRecordCount())),
                .reserved = 0U
            };
        });
    });
}

extern "C" rhino_status rhino_attributes_same(const void* lhs, const void* rhs, bool* same) noexcept {
    return values::boundary(values::borrowed(same), [lhs, rhs] {
        return values::build_from(
            [](const ON_3dmObjectAttributes& left, const ON_3dmObjectAttributes& right) static {
                return &left == &right || (left == right && user_strings_same(left, right) && user_data_same(left, right));
            },
            values::as<ON_3dmObjectAttributes>(lhs),
            values::as<ON_3dmObjectAttributes>(rhs));
    });
}

extern "C" rhino_status rhino_attributes_crc(const void* attributes, uint32_t seed, uint32_t* crc) noexcept {
    return values::boundary(values::borrowed(crc), [attributes, seed] {
        return values::as<ON_3dmObjectAttributes>(attributes).transform([seed](const ON_3dmObjectAttributes& found) { return attributes_crc(found, seed); });
    });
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
                           && values::view_of(left.Description()) == values::view_of(right.Description()) && ON_UuidCompare(left.ParentId(), right.ParentId()) == 0
                           && user_strings_same(left, right) && user_data_same(left, right));
            },
            values::as<ON_HatchPattern>(lhs),
            values::as<ON_HatchPattern>(rhs));
    });
}

extern "C" rhino_status rhino_hatch_loop_count(const void* hatch, int32_t* count) noexcept {
    return values::boundary(values::borrowed(count), [hatch] {
        return values::as<ON_Hatch>(hatch).transform([](const ON_Hatch& found) static { return static_cast<std::int32_t>(found.LoopCount()); });
    });
}

}
