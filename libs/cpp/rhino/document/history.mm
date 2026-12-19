#include "rhino/document/history.h"

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COPIES]

template <std::invocable<ON_SimpleArray<ON_Geometry*>&> Commit>
auto commit_copies(std::span<const ON_Geometry* const> sources, Commit commit) -> std::expected<void, values::Rhino_error> {
    return values::traverse(sources, [](const ON_Geometry* source) static {
        return values::present(source, values::Rhino_error::invalid).and_then([](const ON_Geometry& held) static { return values::adopt(std::unique_ptr<ON_Geometry>{held.Duplicate()}); });
    }).and_then([&](auto copies) {
        return values::simple_array_of(copies, &std::unique_ptr<ON_Geometry>::get).and_then([&](ON_SimpleArray<ON_Geometry*> pointers) {
            return std::invoke(commit, pointers).transform([&] { std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release); });
        });
    });
}

// --- [READS]

struct Value_slot {
    std::reference_wrapper<const CRhinoHistoryRecord> record;
    int id;
    std::wstring_view label;

    auto document() const -> std::uint32_t { return record.get().Document().RuntimeSerialNumber(); }
};

auto record_at(std::int32_t index, const CRhinoDoc& doc) -> std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error> {
    const auto& table = doc.m_history_record_table;
    return values::require(index >= 0 && index < table.HistoryRecordCount(), values::Rhino_error::out_of_range).and_then([&table, index] {
        return values::present(table[index], values::Rhino_error::missing);
    });
}

auto record_of(const ON_UUID& id, const CRhinoDoc& doc) -> std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error> {
    const auto& table = doc.m_history_record_table;
    auto records = std::views::indices(std::max(0, table.HistoryRecordCount())) | std::views::transform([&table](int index) { return values::borrowed(table[index]); }) | std::views::join;
    const auto found = std::ranges::find(records, id, &CRhinoHistoryRecord::HistoryRecordId);
    return values::present(found == records.end() ? nullptr : &*found, values::Rhino_error::missing);
}

auto slot_holds(const Value_slot& slot) -> std::expected<void, values::Rhino_error> {
    ON_wString report;
    ON_TextLog log{report};
    log.PrintNewLine();
    static_cast<void>(slot.record.get().m_hr.ValueReport(log));
    const auto header = std::format(L"\nValue ID {}:", slot.id);
    const auto text = values::view_of(report);
    const auto found = text.find(header);
    return values::require(found != std::wstring_view::npos, values::Rhino_error::missing).and_then([&] {
        const auto kind = text.find_first_not_of(L"\r\n\t ", found + header.size());
        return values::require(kind != std::wstring_view::npos && text.substr(kind).starts_with(slot.label), values::Rhino_error::mismatched);
    });
}

template <typename Source, typename Found>
auto values_at(const Value_slot& slot, int (Source::*get)(int, Found&) const) -> std::expected<Found, values::Rhino_error> {
    const CRhinoHistoryRecord& record = slot.record;
    Found found{};
    const int count = std::invoke(get, std::get<const Source&>(std::tie(record, record.m_hr)), slot.id, found);
    return (count > 0 ? std::expected<void, values::Rhino_error>{} : slot_holds(slot)).transform([&found] { return std::move(found); });
}

auto deliver_nested(const rhino_rows& receiver, const std::ranges::sized_range auto& found, auto own, auto row) -> std::expected<void, values::Rhino_error> {
    return values::traverse(found, own).transform([&](const auto& owned) { values::deliver(receiver, std::views::zip_transform(row, found, owned) | std::ranges::to<std::vector>()); });
}

template <typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const>
    requires values::Same_layout<Encoded, Native>
auto read_values(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, Get).transform([&receiver](const ON_SimpleArray<Native>& found) { values::deliver(receiver, found); });
}

auto read_colors(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, &ON_HistoryRecord::GetColorValues).transform([&receiver](const ON_SimpleArray<ON_Color>& found) {
        values::deliver(receiver, found | std::views::transform([](const ON_Color& color) static { return rhino_color{.argb = values::argb_of(color)}; }) | std::ranges::to<std::vector>());
    });
}

auto read_strings(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, &ON_HistoryRecord::GetStringValues).transform([&receiver](const ON_ClassArray<ON_wString>& found) {
        values::Text_rows texts;
        values::deliver(receiver, found | std::views::transform([&texts](const ON_wString& text) { return texts.view(text); }) | std::ranges::to<std::vector>());
    });
}

auto read_geometries(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, &ON_HistoryRecord::GetGeometryValues).and_then([&receiver](const ON_SimpleArray<const ON_Geometry*>& found) {
        return commit_copies(std::span{found}, [&receiver](const ON_SimpleArray<ON_Geometry*>& copies) {
            values::deliver(receiver, copies);
            return std::expected<void, values::Rhino_error>{};
        });
    });
}

auto read_poly_edges(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, &ON_HistoryRecord::GetPolyEdgeValues).and_then([&](const ON_SimpleArray<const ON_PolyEdgeHistory*>& found) {
        return deliver_nested(
            receiver,
            found,
            [document = slot.document()](const ON_PolyEdgeHistory* edge) {
                return values::present(edge, values::Rhino_error::invalid).transform([document](const ON_PolyEdgeHistory& held) {
                    return held.m_segment | std::views::transform([document](const ON_CurveProxyHistory& segment) {
                        return rhino_curve_proxy{
                            .curve =
                                {.object = {.document = document, .id = std::bit_cast<rhino_uuid>(segment.m_curve_ref.m_uuid)},
                                    .component = std::bit_cast<rhino_component_index>(segment.m_curve_ref.m_component_index)},
                            .reserved0 = 0U,
                            .real_curve = std::bit_cast<rhino_interval>(segment.m_full_real_curve_domain),
                            .sub_curve = std::bit_cast<rhino_interval>(segment.m_sub_real_curve_domain),
                            .proxy = std::bit_cast<rhino_interval>(segment.m_proxy_curve_domain),
                            .segment_edge = std::bit_cast<rhino_interval>(segment.m_segment_edge_domain),
                            .segment_trim = std::bit_cast<rhino_interval>(segment.m_segment_trim_domain),
                            .reversed = segment.m_bReversed,
                            .reserved1 = {}
                        };
                    }) | std::ranges::to<std::vector>();
                });
            },
            [](const ON_PolyEdgeHistory* edge, const std::vector<rhino_curve_proxy>& segments) static {
                return rhino_poly_edge{
                    .segments = segments.data(),
                    .parameters = std::ranges::data(edge->m_t),
                    .segment_count = segments.size(),
                    .parameter_count = std::ranges::size(edge->m_t),
                    .evaluation_mode = edge->m_evaluation_mode,
                    .reserved = 0U
                };
            });
    });
}

auto read_subd_edge_chains(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, &CRhinoHistoryRecord::GetSubDEdgeChainValues).and_then([&](const ON_ClassArray<ON_SubDEdgeChain>& found) {
        return deliver_nested(
            receiver,
            found,
            [](const ON_SubDEdgeChain& chain) static {
                return values::traverse(chain.EdgeChain(), [](const ON_SubDEdgePtr& edge) static {
                    const auto id = static_cast<std::int64_t>(edge.EdgeId());
                    const auto directed = edge.EdgeDirection() == 0U ? id : -id;
                    return values::require(std::in_range<std::int32_t>(directed), values::Rhino_error::out_of_range).transform([directed] { return static_cast<std::int32_t>(directed); });
                });
            },
            [document = slot.document()](const ON_SubDEdgeChain& chain, const std::vector<std::int32_t>& edges) {
                return rhino_subd_edge_chain{.subd = {.document = document, .id = std::bit_cast<rhino_uuid>(chain.PersistentSubDId())}, .reserved = 0U, .edges = edges.data(), .count = edges.size()};
            });
    });
}

auto read_obj_refs(const Value_slot& slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(slot, &CRhinoHistoryRecord::GetRhinoObjRefList).transform([&receiver](const ON_ClassArray<CRhinoObjRef>& found) {
        values::deliver(receiver, found | std::views::transform(values::component_of) | std::ranges::to<std::vector>());
    });
}

// --- [WRITES]

auto poly_edge_of(const rhino_poly_edge& row) -> std::expected<ON_PolyEdgeHistory, values::Rhino_error> {
    const auto counted = [](const auto* _Nullable first, std::size_t count) static {
        return values::bounded_count<int>(count).and_then([first, count](int) { return values::elements_of(first, count); });
    };
    return values::build_from(
        [&row](std::span<const rhino_curve_proxy> segments, std::span<const double> parameters) {
            ON_PolyEdgeHistory edge;
            edge.m_evaluation_mode = row.evaluation_mode;
            std::ranges::for_each(segments, [&edge](const rhino_curve_proxy& stated) {
                ON_CurveProxyHistory& segment = edge.m_segment.AppendNew();
                segment.m_curve_ref.m_uuid = std::bit_cast<ON_UUID>(stated.curve.object.id);
                segment.m_curve_ref.m_component_index = std::bit_cast<ON_COMPONENT_INDEX>(stated.curve.component);
                segment.m_curve_ref.m_rhino_doc_sn = stated.curve.object.document;
                segment.m_bReversed = stated.reversed;
                segment.m_full_real_curve_domain = std::bit_cast<ON_Interval>(stated.real_curve);
                segment.m_sub_real_curve_domain = std::bit_cast<ON_Interval>(stated.sub_curve);
                segment.m_proxy_curve_domain = std::bit_cast<ON_Interval>(stated.proxy);
                segment.m_segment_edge_domain = std::bit_cast<ON_Interval>(stated.segment_edge);
                segment.m_segment_trim_domain = std::bit_cast<ON_Interval>(stated.segment_trim);
            });
            return values::assign_range(edge.m_t, parameters).transform([&edge] { return edge; });
        },
        counted(row.segments, row.segment_count),
        counted(row.parameters, row.parameter_count));
}

auto edge_chain_of(const rhino_subd_edge_chain& row) -> std::expected<ON_SubDEdgeChain, values::Rhino_error> {
    return values::build_from(
        [](const CRhinoSubDObject& object, std::span<const std::int32_t> ids) static {
            const ON_SubDRef subd{object.SubDRef()};
            return values::traverse(ids, [&subd](std::int32_t id) {
                return values::present(subd.SubD().EdgeFromId(static_cast<unsigned int>(std::abs(std::int64_t{id}))), values::Rhino_error::out_of_range).transform([id](const ON_SubDEdge& edge) {
                    return ON_SubDEdgePtr::Create(&edge, id < 0 ? 1U : 0U);
                });
            }).and_then([&](const std::vector<ON_SubDEdgePtr>& edges) {
                return values::filled(ON_SubDEdgeChain{}, values::Rhino_error::invalid, [&](ON_SubDEdgeChain& chain) {
                    return chain.BeginEdgeChain(object.ModelObjectId(), subd, edges.data(), edges.size()) == edges.size();
                });
            });
        },
        values::object_of(row.subd).and_then([](const CRhinoObject& object) static { return values::as<CRhinoSubDObject>(object); }),
        values::elements_of(row.edges, row.count));
}

template <typename Native, bool (CRhinoHistory::*Set)(int, int, const Native*)>
auto write_values(CRhinoHistory& history, int slot, std::span<const Native> rows) -> std::expected<void, values::Rhino_error> {
    return values::require(std::invoke(Set, history, slot, static_cast<int>(rows.size()), rows.data()), values::Rhino_error::declined);
}

auto write_colors(CRhinoHistory& history, int slot, std::span<const rhino_color> rows) -> std::expected<void, values::Rhino_error> {
    const auto colors = rows | std::views::transform(values::color_of) | std::ranges::to<std::vector>();
    return write_values<ON_Color, &CRhinoHistory::SetColorValues>(history, slot, colors);
}

auto write_strings(CRhinoHistory& history, int slot, std::span<const rhino_text> rows) -> std::expected<void, values::Rhino_error> {
    ON_ClassArray<ON_wString> texts{rows.size()};
    return values::each(rows, [&texts](const rhino_text& row) { return values::terminated_text(row).transform([&texts](const ON_wString& text) { texts.Append(text); }); }).and_then([&] {
        return values::require(history.SetStringValues(slot, texts), values::Rhino_error::declined);
    });
}

auto write_geometries(CRhinoHistory& history, int slot, std::span<const ON_Geometry* const> sources) -> std::expected<void, values::Rhino_error> {
    return commit_copies(sources, [&](const ON_SimpleArray<ON_Geometry*>& copies) { return values::require(history.SetGeometryValues(slot, copies), values::Rhino_error::declined); });
}

auto write_poly_edges(CRhinoHistory& history, int slot, std::span<const rhino_poly_edge> rows) -> std::expected<void, values::Rhino_error> {
    return values::traverse(rows, poly_edge_of).and_then([&](const std::vector<ON_PolyEdgeHistory>& stated) {
        const auto documents = stated | std::views::transform(&ON_PolyEdgeHistory::m_segment) | std::views::join | std::views::transform([](const ON_CurveProxyHistory& segment) static {
            return segment.m_curve_ref.m_rhino_doc_sn;
        });
        return values::require(!std::ranges::empty(documents) && std::ranges::adjacent_find(documents, std::ranges::not_equal_to{}) == std::ranges::end(documents), values::Rhino_error::invalid)
            .and_then([&] { return values::document_of(*std::ranges::begin(documents)); })
            .and_then([&](CRhinoDoc& doc) {
                return values::traverse(stated, [&doc](const ON_PolyEdgeHistory& edge) {
                    return values::filled(std::make_unique<CRhinoPolyEdge>(), values::Rhino_error::invalid, [&](const std::unique_ptr<CRhinoPolyEdge>& created) { return created->Create(doc, edge); });
                }).and_then([&](const std::vector<std::unique_ptr<CRhinoPolyEdge>>& edges) {
                    const auto pointers = edges | std::views::transform(&std::unique_ptr<CRhinoPolyEdge>::get) | std::ranges::to<std::vector<const CRhinoPolyEdge*>>();
                    return values::require(history.SetPolyEdgeValues(doc, slot, static_cast<int>(pointers.size()), pointers.data()), values::Rhino_error::declined);
                });
            });
    });
}

auto write_subd_edge_chains(CRhinoHistory& history, int slot, std::span<const rhino_subd_edge_chain> rows) -> std::expected<void, values::Rhino_error> {
    return values::traverse(rows, edge_chain_of).and_then([&](const std::vector<ON_SubDEdgeChain>& chains) {
        return values::simple_array_of(chains, [](const ON_SubDEdgeChain& chain) static { return &chain; }).and_then([&](const ON_SimpleArray<const ON_SubDEdgeChain*>& pointers) {
            return values::require(history.SetSubDEdgeChainValues(slot, pointers), values::Rhino_error::declined);
        });
    });
}

auto write_obj_refs(CRhinoHistory& history, int slot, std::span<const rhino_object_component> rows) -> std::expected<void, values::Rhino_error> {
    return values::traverse(rows, [](const rhino_object_component& row) static {
        return values::reference_of(row).and_then([](std::optional<CRhinoObjRef> found) static { return values::present(std::move(found), values::Rhino_error::invalid); });
    }).and_then([&](const std::vector<CRhinoObjRef>& references) { return write_values<CRhinoObjRef, &CRhinoHistory::SetObjRefValues>(history, slot, references); });
}

// --- [KINDS]

struct Value_kind {
    std::wstring_view label;
    std::expected<void, values::Rhino_error> (*read)(const Value_slot&, const rhino_rows&);
    std::expected<void, values::Rhino_error> (*write)(CRhinoHistory&, int, const void* _Nullable, std::size_t);
    bool on_main_thread;
};

template <typename Element,
    std::expected<void, values::Rhino_error> (*Read)(const Value_slot&, const rhino_rows&),
    std::expected<void, values::Rhino_error> (*Write)(CRhinoHistory&, int, std::span<const Element>)>
consteval auto value_kind(std::wstring_view label, bool on_main_thread) -> Value_kind {
    return {
        .label = label,
        .read = Read,
        .write =
            [](CRhinoHistory& history, int slot, const void* _Nullable first, std::size_t count) static {
                return values::elements_of(static_cast<const Element*>(first), count).and_then(std::bind_front<Write>(std::ref(history), slot));
            },
        .on_main_thread = on_main_thread
    };
}

template <typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const, bool (CRhinoHistory::*Set)(int, int, const Native*)>
consteval auto native_kind(std::wstring_view label) -> Value_kind {
    return value_kind<Native, &read_values<Encoded, Native, Get>, &write_values<Native, Set>>(label, false);
}

constexpr values::Correspondence value_kinds{
    values::Row{.encoded = rhino_history_value_kind_geometries, .decoded = value_kind<const ON_Geometry*, &read_geometries, &write_geometries>(L"geometry value", false)},
    values::Row{.encoded = rhino_history_value_kind_transforms, .decoded = native_kind<rhino_xform, ON_Xform, &ON_HistoryRecord::GetXformValues, &CRhinoHistory::SetXformValues>(L"xform value")},
    values::Row{.encoded = rhino_history_value_kind_bools, .decoded = native_kind<bool, bool, &ON_HistoryRecord::GetBoolValues, &CRhinoHistory::SetBoolValues>(L"bool value")},
    values::Row{.encoded = rhino_history_value_kind_points, .decoded = native_kind<rhino_point, ON_3dPoint, &ON_HistoryRecord::GetPointValues, &CRhinoHistory::SetPointValues>(L"point value")},
    values::Row{.encoded = rhino_history_value_kind_vectors, .decoded = native_kind<rhino_vector, ON_3dVector, &ON_HistoryRecord::GetVectorValues, &CRhinoHistory::SetVectorValues>(L"vector value")},
    values::Row{.encoded = rhino_history_value_kind_colors, .decoded = value_kind<rhino_color, &read_colors, &write_colors>(L"color value", false)},
    values::Row{.encoded = rhino_history_value_kind_strings, .decoded = value_kind<rhino_text, &read_strings, &write_strings>(L"string value", false)},
    values::Row{.encoded = rhino_history_value_kind_poly_edges, .decoded = value_kind<rhino_poly_edge, &read_poly_edges, &write_poly_edges>(L"polyedge value", true)},
    values::Row{.encoded = rhino_history_value_kind_subd_edge_chains, .decoded = value_kind<rhino_subd_edge_chain, &read_subd_edge_chains, &write_subd_edge_chains>(L"SubD edge chain value", true)},
    values::Row{.encoded = rhino_history_value_kind_obj_refs, .decoded = value_kind<rhino_object_component, &read_obj_refs, &write_obj_refs>(L"objref value", true)}
};

auto read_slot(std::uint32_t document, auto lookup, rhino_history_value_kind kind, std::int32_t slot, const rhino_rows& rows) noexcept -> rhino_status {
    return values::boundary(
        [&](const rhino_rows& receiver) {
            return values::build_from([&](const CRhinoHistoryRecord& record, const Value_kind& found) { return found.read({.record = record, .id = slot, .label = found.label}, receiver); },
                document_at(document).and_then(lookup),
                value_kinds.decode(kind));
        },
        values::receiver_of(rows));
}

// --- [RESULTS]

constexpr auto set_dimension = [](auto& object, const auto& source, std::optional<const CRhinoObject&>) static {
    object.SetDimension(&source);
    return object.GetDimension() != nullptr;
};

template <typename Object, std::derived_from<ON_Geometry> Geometry, auto Set>
    requires std::predicate<decltype(Set), Object&, const Geometry&, std::optional<const CRhinoObject&>>
auto replacement_of(const ON_Geometry& geometry, std::optional<const CRhinoObject&> original, std::optional<const ON_3dmObjectAttributes&> attributes)
    -> std::optional<std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error>> {
    return values::borrowed(Geometry::Cast(&geometry)).transform([&](const Geometry& source) {
        auto object = attributes ? std::make_unique<Object>(*attributes) : std::make_unique<Object>();
        return values::require(std::invoke(Set, *object, source, original), values::Rhino_error::invalid).transform([&object] { return std::unique_ptr<CRhinoObject>{std::move(object)}; });
    });
}

constexpr std::array replacements{
    &replacement_of<CRhinoClippingPlaneObject,
        ON_ClippingPlaneSurface,
        [](CRhinoClippingPlaneObject& object, const ON_ClippingPlaneSurface& source, std::optional<const CRhinoObject&>) static { return object.SetClippingPlaneSurface(source); }>,
    &replacement_of<CRhinoDetailViewObject,
        ON_DetailView,
        [](CRhinoDetailViewObject& object, const ON_DetailView& source, std::optional<const CRhinoObject&>) static { return object.SetDetailView(source); }>,
    &replacement_of<CRhinoMorphControl,
        ON_MorphControl,
        [](CRhinoMorphControl& object, const ON_MorphControl& source, std::optional<const CRhinoObject&> original) static {
            const auto held =
                original.and_then([](const CRhinoObject& prior) static { return values::borrowed(CRhinoMorphControl::Cast(&prior)); }).and_then([](const CRhinoMorphControl& control) static {
                    return values::borrowed(control.Control());
                });
            ON_MorphControl staged{source};
            staged.m_captive_id = held ? held->m_captive_id : ON_UuidList{};
            return object.SetControl(staged);
        }>,
    &replacement_of<CRhinoCageObject, ON_NurbsCage, [](CRhinoCageObject& object, const ON_NurbsCage& source, std::optional<const CRhinoObject&>) static { return object.SetCage(source); }>,
    &replacement_of<CRhinoCentermark, ON_Centermark, set_dimension>,
    &replacement_of<CRhinoDimOrdinate, ON_DimOrdinate, set_dimension>
};

auto replace_result(CRhinoObjectPair& result, const ON_Geometry& geometry, std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>> attributes) -> std::expected<void, values::Rhino_error> {
    const std::optional<const CRhinoObject&> original = values::borrowed(result.m_object[0]);
    const auto effective = values::borrowed(attributes ? &attributes->get() : original ? &original->Attributes() : nullptr);
    auto staged = replacements | std::views::transform([&](auto replace) { return replace(geometry, original, effective); }) | std::views::join;
    const auto first = staged.begin();
    return (first == staged.end() ? std::unexpected{ON_Light::Cast(&geometry) != nullptr ? values::Rhino_error::unsupported : values::Rhino_error::mismatched} : std::move(*first))
        .transform([&result](std::unique_ptr<CRhinoObject> replacement) { const std::unique_ptr<CRhinoObject> replaced{std::exchange(result.m_object[1], replacement.release())}; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_history_record_find(uint32_t document, rhino_uuid record, int32_t* table_index) noexcept {
    return values::boundary(values::borrowed(table_index),
        [document, id = std::bit_cast<ON_UUID>(record)] { return document_at(document).and_then(std::bind_front(record_of, id)).transform(&CRhinoHistoryRecord::RecordIndex); });
}

extern "C" rhino_status rhino_history_values_read(uint32_t document, rhino_uuid record, rhino_history_value_kind kind, int32_t slot, rhino_rows values) noexcept {
    return read_slot(document, std::bind_front(record_of, std::bit_cast<ON_UUID>(record)), kind, slot, values);
}

extern "C" rhino_status rhino_history_values_read_at(uint32_t document, int32_t table_index, rhino_history_value_kind kind, int32_t slot, rhino_rows values) noexcept {
    return read_slot(document, std::bind_front(record_at, table_index), kind, slot, values);
}

extern "C" rhino_status rhino_history_values_write(void* record, rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count) noexcept {
    return values::boundary(
        [=](CRhinoHistory& history) {
            return values::bounded_count<int>(count).and_then([kind](int) { return value_kinds.decode(kind); }).and_then([&](const Value_kind& found) {
                return (found.on_main_thread ? values::require_main_thread() : std::expected<void, values::Rhino_error>{}).and_then([&] { return found.write(history, slot, values, count); });
            });
        },
        values::borrowed(static_cast<CRhinoHistory*>(record)));
}

extern "C" rhino_status rhino_history_relation_read(rhino_object object, rhino_uuid other, rhino_history_relation* relation) noexcept {
    return values::boundary(values::borrowed(relation), [object, id = std::bit_cast<ON_UUID>(other)] {
        return object_at(object).and_then([&id](const CRhinoObject& found) {
            return values::present(found.Document(), values::Rhino_error::missing).transform([&](const CRhinoDoc& doc) {
                const auto history = values::borrowed(found.HistoryRecord());
                return rhino_history_relation{
                    .missing_antecedents = history.transform(&CRhinoHistoryRecord::MissingAntecedents).value_or(false),
                    .descendant = doc.m_history_record_table.IsHistoryDescendant(&found, id),
                    .antecedent = history.transform([&id](const CRhinoHistoryRecord& record) { return record.IsAntecedent(id); }).value_or(false),
                    .reserved = 0U
                };
            });
        });
    });
}

extern "C" rhino_status rhino_history_record_info_read(uint32_t document, rhino_uuid record, rhino_history_record_info* info, rhino_rows antecedents, rhino_rows descendants) noexcept {
    return values::boundary(
        values::borrowed(info),
        [document, id = std::bit_cast<ON_UUID>(record)](const rhino_rows& antecedent_receiver, const rhino_rows& descendant_receiver) {
            return document_at(document).and_then(std::bind_front(record_of, id)).and_then([&antecedent_receiver, &descendant_receiver](const CRhinoHistoryRecord& found) {
                ON_SimpleArray<ON_UUID> antecedent_ids;
                ON_SimpleArray<ON_UUID> descendant_ids;
                return values::require(found.GetAntecedents(antecedent_ids) >= 0 && found.GetDescendants(descendant_ids) >= 0, values::Rhino_error::failed).transform([&] {
                    values::deliver(antecedent_receiver, antecedent_ids);
                    values::deliver(descendant_receiver, descendant_ids);
                    return rhino_history_record_info{.command_id = std::bit_cast<rhino_uuid>(found.m_hr.m_command_id), .version = found.HistoryVersion(), .reserved = 0U};
                });
            });
        },
        values::receiver_of(antecedents),
        values::receiver_of(descendants));
}

extern "C" rhino_status rhino_history_record_purge(uint32_t document, rhino_uuid record) noexcept {
    return values::boundary([document, id = std::bit_cast<ON_UUID>(record)] {
        return document_at(document).and_then([&id](CRhinoDoc& found) { return values::require(found.m_history_record_table.PurgeHistoryRecord(id) > 0, values::Rhino_error::missing); });
    });
}

extern "C" rhino_status rhino_history_breaks_count(rhino_broken_count disposition, int32_t* count) noexcept {
    return values::boundary(values::borrowed(count), [disposition] {
        return values::require_main_thread().and_then([disposition] {
            return values::build_from(
                [](rhino_broken_count stated, CRhinoHistoryManager& manager) static {
                    const auto consume = [&manager] {
                        const auto broken = manager.BrokenRecordCount();
                        manager.ZeroBrokenRecordCounter();
                        return broken;
                    };
                    return stated == rhino_broken_count_zeroed ? consume() : manager.BrokenRecordCount();
                },
                values::enumerator_of(disposition),
                values::present(RhinoHistoryManager(), values::Rhino_error::missing));
        });
    });
}

extern "C" rhino_status rhino_history_breaks_report(uint32_t document, rhino_history_action action, rhino_uuid command) noexcept {
    return values::boundary([document, action, id = std::bit_cast<ON_UUID>(command)] {
        return document_at(document).and_then([&](const CRhinoDoc& found) {
            return values::build_from(
                [&](CRhinoHistoryManager& history, rhino_history_action stated, const std::optional<std::reference_wrapper<CRhinoCommand>>& issued) {
                    history.CheckForBrokenRecords(static_cast<int>(stated), found.RuntimeSerialNumber(), issued ? &issued->get() : nullptr);
                },
                values::present(RhinoHistoryManager(), values::Rhino_error::missing),
                values::enumerator_of(action),
                values::decode_optional(ON_UuidIsNil(id) ? std::nullopt : std::optional<const ON_UUID&>{id},
                    [](const ON_UUID& held) static { return values::present(RhinoApp().RhinoCommandManager().LookupCommand(held), values::Rhino_error::missing); }));
        });
    });
}

extern "C" rhino_status rhino_history_replay(uint32_t document) noexcept {
    return values::boundary([document] {
        return document_at(document).and_then([](CRhinoDoc& found) static {
            return values::present(RhinoHistoryManager(&found), values::Rhino_error::missing).and_then([&](CRhinoHistoryManager& manager) {
                const auto result = manager.UpdateDescendants(found);
                return values::require(result == CRhinoCommand::success || result == CRhinoCommand::nothing, values::Rhino_error::declined);
            });
        });
    });
}

extern "C" rhino_status rhino_history_result_update(void* results, int32_t index, const void* geometry, const void* _Nullable attributes) noexcept {
    return values::boundary(
        [index, geometry, attributes](ON_SimpleArray<CRhinoObjectPair>& pairs) {
            return values::require_main_thread().and_then([&] { return values::require(index >= 0 && index < pairs.Count(), values::Rhino_error::out_of_range); }).and_then([&] {
                return values::build_from(
                    [&](const ON_Geometry& held, const std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>>& stated) { return replace_result(pairs[index], held, stated); },
                    values::as<ON_Geometry>(geometry),
                    values::decode_optional(values::borrowed(static_cast<const ON_Object*>(attributes)), [](const ON_Object& held) static { return values::as<ON_3dmObjectAttributes>(held); }));
            });
        },
        values::borrowed(static_cast<ON_SimpleArray<CRhinoObjectPair>*>(results)));
}

}
