#include "rhino/document/history.h"

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Input_request {
    std::reference_wrapper<const CRhinoHistoryRecord> record;
    int slot;
    rasm_rhino_rows receiver;
};

struct Input_update {
    std::reference_wrapper<CRhinoHistory> history;
    int slot;
    const void* _Nullable rows;
    std::size_t count;
};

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

auto record_of(const CRhinoDoc& doc, const ON_UUID& id) -> std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error> {
    const auto& table = doc.m_history_record_table;
    auto records = std::views::indices(table.HistoryRecordCount()) | std::views::transform([&table](int index) { return values::borrowed(table[index]); }) | std::views::join;
    const auto found = std::ranges::find(records, id, &CRhinoHistoryRecord::HistoryRecordId);
    return found == std::ranges::end(records) ? std::unexpected{values::Rhino_error::missing} : std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error>{*found};
}

template <typename Source, typename Found>
auto values_at(const Source& source, int slot, int (Source::*get)(int, Found&) const) -> std::expected<Found, values::Rhino_error> {
    return values::filled(Found{}, values::Rhino_error::missing, [&](Found& found) { return std::invoke(get, source, slot, found) > 0; });
}

auto deliver_nested(const rasm_rhino_rows& receiver, const std::ranges::forward_range auto& found, auto own, auto row) -> void {
    const auto owned = found | std::views::transform(own) | std::ranges::to<std::vector>();
    values::deliver(receiver, std::views::zip_transform(row, found, owned) | std::ranges::to<std::vector>());
}

template <typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const>
    requires values::Same_layout<Encoded, Native>
auto read_values(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    return values_at(request.record.get().m_hr, request.slot, Get).transform([&request](const ON_SimpleArray<Native>& found) { values::deliver(request.receiver, found); });
}

template <auto Get, auto Encode>
auto read_encoded(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    return values_at(request.record.get().m_hr, request.slot, Get).transform([&request](const auto& found) {
        values::Text_rows texts;
        values::deliver(request.receiver, found | std::views::transform(std::bind_back(Encode, std::ref(texts))) | std::ranges::to<std::vector>());
    });
}

auto read_geometries(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    return values_at(request.record.get().m_hr, request.slot, &ON_HistoryRecord::GetGeometryValues).and_then([&request](const ON_SimpleArray<const ON_Geometry*>& found) {
        return commit_copies(std::span{found}, [&request](const ON_SimpleArray<ON_Geometry*>& copies) {
            values::deliver(request.receiver, copies);
            return std::expected<void, values::Rhino_error>{};
        });
    });
}

auto read_poly_edges(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    return values_at(request.record.get().m_hr, request.slot, &ON_HistoryRecord::GetPolyEdgeValues).transform([&request](const ON_SimpleArray<const ON_PolyEdgeHistory*>& found) {
        deliver_nested(
            request.receiver,
            found,
            [document = request.record.get().Document().RuntimeSerialNumber()](const ON_PolyEdgeHistory* edge) {
                return edge->m_segment | std::views::transform([document](const ON_CurveProxyHistory& segment) {
                    return rasm_rhino_curve_proxy{
                        .curve =
                            {.object = {.document = document, .id = std::bit_cast<rasm_rhino_uuid>(segment.m_curve_ref.m_uuid)},
                                .component = std::bit_cast<rasm_rhino_component_index>(segment.m_curve_ref.m_component_index)},
                        .reserved0 = 0U,
                        .real_curve = std::bit_cast<rasm_rhino_interval>(segment.m_full_real_curve_domain),
                        .sub_curve = std::bit_cast<rasm_rhino_interval>(segment.m_sub_real_curve_domain),
                        .proxy = std::bit_cast<rasm_rhino_interval>(segment.m_proxy_curve_domain),
                        .segment_edge = std::bit_cast<rasm_rhino_interval>(segment.m_segment_edge_domain),
                        .segment_trim = std::bit_cast<rasm_rhino_interval>(segment.m_segment_trim_domain),
                        .reversed = segment.m_bReversed,
                        .reserved1 = {}
                    };
                }) | std::ranges::to<std::vector>();
            },
            [](const ON_PolyEdgeHistory* edge, const std::vector<rasm_rhino_curve_proxy>& segments) static {
                return rasm_rhino_poly_edge{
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

auto read_subd_edge_chains(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    return values_at(request.record.get(), request.slot, &CRhinoHistoryRecord::GetSubDEdgeChainValues).transform([&request](const ON_ClassArray<ON_SubDEdgeChain>& found) {
        deliver_nested(
            request.receiver,
            found,
            [](const ON_SubDEdgeChain& chain) static {
                return chain.EdgeChain() | std::views::transform([](const ON_SubDEdgePtr& edge) static {
                    const auto id = static_cast<std::int32_t>(edge.EdgeId());
                    return edge.EdgeDirection() == 0U ? id : -id;
                }) | std::ranges::to<std::vector>();
            },
            [document = request.record.get().Document().RuntimeSerialNumber()](const ON_SubDEdgeChain& chain, const std::vector<std::int32_t>& edges) {
                return rasm_rhino_subd_edge_chain{
                    .subd = {.document = document, .id = std::bit_cast<rasm_rhino_uuid>(chain.PersistentSubDId())}, .reserved = 0U, .edges = edges.data(), .count = edges.size()
                };
            });
    });
}

constexpr values::Correspondence readers{
    values::Row{.encoded = rasm_rhino_history_value_kind_geometries, .decoded = &read_geometries},
    values::Row{.encoded = rasm_rhino_history_value_kind_transforms, .decoded = &read_values<rasm_rhino_xform, ON_Xform, &ON_HistoryRecord::GetXformValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_bools, .decoded = &read_values<bool, bool, &ON_HistoryRecord::GetBoolValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_points, .decoded = &read_values<rasm_rhino_point, ON_3dPoint, &ON_HistoryRecord::GetPointValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_vectors, .decoded = &read_values<rasm_rhino_vector, ON_3dVector, &ON_HistoryRecord::GetVectorValues>},
    values::Row{
        .encoded = rasm_rhino_history_value_kind_colors,
        .decoded = &read_encoded<&ON_HistoryRecord::GetColorValues, [](const ON_Color& color, values::Text_rows&) static { return rasm_rhino_color{.argb = values::argb_of(color)}; }>
    },
    values::Row{
        .encoded = rasm_rhino_history_value_kind_strings,
        .decoded = &read_encoded<&ON_HistoryRecord::GetStringValues, [](const ON_wString& text, values::Text_rows& texts) static { return texts.view(text); }>
    },
    values::Row{.encoded = rasm_rhino_history_value_kind_poly_edges, .decoded = &read_poly_edges},
    values::Row{.encoded = rasm_rhino_history_value_kind_subd_edge_chains, .decoded = &read_subd_edge_chains}
};

// --- [WRITES]

auto poly_edge_of(const rasm_rhino_poly_edge& row) -> std::expected<ON_PolyEdgeHistory, values::Rhino_error> {
    return values::build_from(
        [&row](std::span<const rasm_rhino_curve_proxy> segments, std::span<const double> parameters) {
            ON_PolyEdgeHistory edge;
            edge.m_evaluation_mode = row.evaluation_mode;
            std::ranges::for_each(segments, [&edge](const rasm_rhino_curve_proxy& stated) {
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
        values::elements_of(row.segments, row.segment_count),
        values::elements_of(row.parameters, row.parameter_count));
}

auto edge_chain_of(const rasm_rhino_subd_edge_chain& row) -> std::expected<ON_SubDEdgeChain, values::Rhino_error> {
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

auto write_transforms(CRhinoHistory& history, int slot, std::span<const ON_Xform> transforms) -> std::expected<void, values::Rhino_error> {
    return values::require(history.SetXformValues(slot, static_cast<int>(transforms.size()), transforms.data()), values::Rhino_error::declined);
}

auto write_geometries(CRhinoHistory& history, int slot, std::span<const ON_Geometry* const> sources) -> std::expected<void, values::Rhino_error> {
    return commit_copies(sources, [&](const ON_SimpleArray<ON_Geometry*>& copies) { return values::require(history.SetGeometryValues(slot, copies), values::Rhino_error::declined); });
}

auto write_poly_edges(CRhinoHistory& history, int slot, std::span<const rasm_rhino_poly_edge> rows) -> std::expected<void, values::Rhino_error> {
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
                    return values::simple_array_of(edges, &std::unique_ptr<CRhinoPolyEdge>::get).and_then([&](const ON_SimpleArray<CRhinoPolyEdge*>& pointers) {
                        return values::require(history.SetPolyEdgeValues(doc, slot, pointers.Count(), pointers.Array()), values::Rhino_error::declined);
                    });
                });
            });
    });
}

auto write_subd_edge_chains(CRhinoHistory& history, int slot, std::span<const rasm_rhino_subd_edge_chain> rows) -> std::expected<void, values::Rhino_error> {
    return values::traverse(rows, edge_chain_of).and_then([&](const std::vector<ON_SubDEdgeChain>& chains) {
        return values::simple_array_of(chains, [](const ON_SubDEdgeChain& chain) static { return &chain; }).and_then([&](const ON_SimpleArray<const ON_SubDEdgeChain*>& pointers) {
            return values::require(history.SetSubDEdgeChainValues(slot, pointers), values::Rhino_error::declined);
        });
    });
}

template <typename Element, auto Write>
auto write_rows(const Input_update& update) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<const Element*>(update.rows), update.count).and_then([&update](std::span<const Element> stated) {
        return std::invoke(Write, update.history.get(), update.slot, stated);
    });
}

constexpr values::Correspondence writers{
    values::Row{.encoded = rasm_rhino_history_value_kind_geometries, .decoded = &write_rows<const ON_Geometry*, &write_geometries>},
    values::Row{.encoded = rasm_rhino_history_value_kind_transforms, .decoded = &write_rows<ON_Xform, &write_transforms>},
    values::Row{.encoded = rasm_rhino_history_value_kind_poly_edges, .decoded = &write_rows<rasm_rhino_poly_edge, &write_poly_edges>},
    values::Row{.encoded = rasm_rhino_history_value_kind_subd_edge_chains, .decoded = &write_rows<rasm_rhino_subd_edge_chain, &write_subd_edge_chains>}
};

// --- [RESULTS]

template <typename Object, typename Geometry>
auto replace_result(CRhinoObjectPair& result, const Geometry& geometry, std::predicate<Object&, const Geometry&> auto set) -> std::expected<void, values::Rhino_error> {
    auto object = result.m_object[0] == nullptr ? std::make_unique<Object>() : std::make_unique<Object>(result.m_object[0]->Attributes());
    return values::require(std::invoke(set, *object, geometry), values::Rhino_error::invalid).transform([&] {
        const std::unique_ptr<CRhinoObject> replaced{std::exchange(result.m_object[1], object.release())};
    });
}

template <typename Object, typename Geometry>
auto replace_dimension(CRhinoObjectPair& result, const Geometry& geometry) -> std::expected<void, values::Rhino_error> {
    return replace_result<Object>(result, geometry, [](Object& object, const Geometry& source) static {
        object.SetDimension(&source);
        return object.GetDimension() != nullptr;
    });
}

auto replace_history_result(CRhinoObjectPair& result, const ON_Geometry& geometry) -> std::expected<void, values::Rhino_error> {
    const auto preserve_captives = [&](const ON_MorphControl& replacement) {
        const auto original = values::borrowed(CRhinoMorphControl::Cast(result.m_object[0])).and_then([](const CRhinoMorphControl& object) static { return values::borrowed(object.Control()); });
        ON_MorphControl staged{replacement};
        staged.m_captive_id = original ? original->m_captive_id : ON_UuidList{};
        return replace_result<CRhinoMorphControl>(result, staged, [](CRhinoMorphControl& object, const ON_MorphControl& control) static { return object.SetControl(control); });
    };
    return values::borrowed(ON_MorphControl::Cast(&geometry))
        .transform(preserve_captives)
        .or_else([&] {
            return values::borrowed(ON_NurbsCage::Cast(&geometry)).transform([&](const ON_NurbsCage& cage) {
                return replace_result<CRhinoCageObject>(result, cage, [](CRhinoCageObject& object, const ON_NurbsCage& source) static { return object.SetCage(source); });
            });
        })
        .or_else([&] { return values::borrowed(ON_Centermark::Cast(&geometry)).transform([&](const ON_Centermark& mark) { return replace_dimension<CRhinoCentermark>(result, mark); }); })
        .or_else([&] { return values::borrowed(ON_DimOrdinate::Cast(&geometry)).transform([&](const ON_DimOrdinate& dimension) { return replace_dimension<CRhinoDimOrdinate>(result, dimension); }); })
        .value_or(std::unexpected{values::Rhino_error::mismatched});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_history_values_read(uint32_t document, rasm_rhino_uuid record, rasm_rhino_history_value_kind kind, int32_t slot, rasm_rhino_rows values) noexcept {
    return values::boundary(
        [=](const auto&) {
            return values::build_from([&](const CRhinoHistoryRecord& source, auto read) { return read(Input_request{.record = source, .slot = slot, .receiver = values}); },
                values::document_of(document).and_then([id = std::bit_cast<ON_UUID>(record)](const CRhinoDoc& found) { return record_of(found, id); }),
                readers.decode(kind));
        },
        values::borrowed(values.receive));
}

extern "C" rasm_rhino_status rasm_rhino_history_values_write(void* record, rasm_rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count) noexcept {
    return values::boundary(
        [=](CRhinoHistory& history) {
            return values::require(std::in_range<int>(count), values::Rhino_error::out_of_range)
                .and_then([kind] { return values::enumerator_of(kind); })
                .and_then(
                    [](rasm_rhino_history_value_kind stated) static { return writers.decode(stated).transform_error([](values::Rhino_error) static { return values::Rhino_error::unsupported; }); })
                .and_then([&](auto write) { return write(Input_update{.history = history, .slot = slot, .rows = values, .count = count}); });
        },
        values::borrowed(static_cast<CRhinoHistory*>(record)));
}

extern "C" rasm_rhino_status rasm_rhino_history_relation_read(rasm_rhino_object object, rasm_rhino_uuid other, rasm_rhino_history_relation* relation) noexcept {
    return values::boundary(values::borrowed(relation), [object, id = std::bit_cast<ON_UUID>(other)] {
        return values::build_from(
            [&id](const CRhinoDoc& doc, const CRhinoObject& found) {
                const auto history = values::borrowed(found.HistoryRecord());
                return rasm_rhino_history_relation{
                    .missing_antecedents = history.transform(&CRhinoHistoryRecord::MissingAntecedents).value_or(false),
                    .descendant = doc.m_history_record_table.IsHistoryDescendant(&found, id),
                    .antecedent = history.transform([&id](const CRhinoHistoryRecord& record) { return record.IsAntecedent(id); }).value_or(false),
                    .reserved = 0U
                };
            },
            values::document_of(object.document),
            values::object_of(object));
    });
}

extern "C" rasm_rhino_status rasm_rhino_history_breaks_count(bool resets, int32_t* count) noexcept {
    return values::boundary(values::borrowed(count), [resets] {
        return values::present(RhinoHistoryManager(), values::Rhino_error::missing).transform([resets](CRhinoHistoryManager& manager) {
            const auto zeroed = [](CRhinoHistoryManager& held) static {
                const std::int32_t broken{held.BrokenRecordCount()};
                held.ZeroBrokenRecordCounter();
                return broken;
            };
            return resets ? zeroed(manager) : std::int32_t{manager.BrokenRecordCount()};
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_history_breaks_report(uint32_t document, rasm_rhino_history_action action, rasm_rhino_uuid command) noexcept {
    return values::boundary([document, action, id = std::bit_cast<ON_UUID>(command)] {
        return values::build_from(
            [](CRhinoHistoryManager& manager, const CRhinoDoc& found, rasm_rhino_history_action stated, std::optional<std::reference_wrapper<CRhinoCommand>> issued) static {
                manager.CheckForBrokenRecords(static_cast<int>(stated), found.RuntimeSerialNumber(), issued ? &issued->get() : nullptr);
            },
            values::present(RhinoHistoryManager(), values::Rhino_error::missing),
            values::document_of(document),
            values::enumerator_of(action),
            values::decode_optional(ON_UuidIsNil(id) ? std::nullopt : std::optional<const ON_UUID&>{id},
                [](const ON_UUID& held) static { return values::present(RhinoApp().RhinoCommandManager().LookupCommand(held), values::Rhino_error::missing); }));
    });
}

extern "C" rasm_rhino_status rasm_rhino_history_replay(uint32_t document) noexcept {
    return values::boundary([document] {
        return values::document_of(document).and_then([](CRhinoDoc& found) static {
            return values::present(RhinoHistoryManager(&found), values::Rhino_error::missing).and_then([&](CRhinoHistoryManager& manager) {
                const auto result = manager.UpdateDescendants(found);
                return values::require(result == CRhinoCommand::success || result == CRhinoCommand::nothing, values::Rhino_error::declined);
            });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_history_result_update(void* results, int32_t index, const void* geometry) noexcept {
    return values::boundary(
        [index, geometry](ON_SimpleArray<CRhinoObjectPair>& pairs) {
            return values::require(index >= 0 && index < pairs.Count(), values::Rhino_error::out_of_range).and_then([&] {
                return values::as<ON_Geometry>(geometry).and_then([&](const ON_Geometry& held) { return replace_history_result(pairs[index], held); });
            });
        },
        values::borrowed(static_cast<ON_SimpleArray<CRhinoObjectPair>*>(results)));
}

extern "C" rasm_rhino_status rasm_rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rasm_rhino_undo_result* result) noexcept {
    return values::boundary(values::borrowed(result), [document, minimum, budget] {
        return values::require(std::in_range<int>(minimum), values::Rhino_error::out_of_range).and_then([=] {
            return values::document_of(document).transform([=](CRhinoDoc& found) {
                const auto removed = found.CullUndoRecords(static_cast<int>(minimum), budget);
                return rasm_rhino_undo_result{.remaining_bytes = found.UndoRecordMemorySize(), .records_removed = removed, .reserved = 0U};
            });
        });
    });
}

}
