#include "rhino/document/history/records.h"

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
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

struct Write_request {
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

template <typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const>
    requires values::Same_layout<Encoded, Native>
auto read_values(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<Native> found;
    return values::require(std::invoke(Get, request.record.get().m_hr, request.slot, found) > 0, values::Rhino_error::missing).transform([&] { values::deliver(request.receiver, found); });
}

auto read_colors(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_Color> found;
    return values::require(request.record.get().m_hr.GetColorValues(request.slot, found) > 0, values::Rhino_error::missing).transform([&] {
        const auto rows = found | std::views::transform([](const ON_Color& color) static { return rasm_rhino_color{.argb = values::argb_of(color)}; }) | std::ranges::to<std::vector>();
        values::deliver(request.receiver, rows);
    });
}

auto read_strings(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    ON_ClassArray<ON_wString> found;
    return values::require(request.record.get().m_hr.GetStringValues(request.slot, found) > 0, values::Rhino_error::missing).transform([&] {
        values::Text_rows texts;
        const auto rows =
            found | std::views::transform([&texts](const ON_wString& text) { return texts.view(std::wstring_view{text.Array(), text.UnsignedLength()}); }) | std::ranges::to<std::vector>();
        values::deliver(request.receiver, rows);
    });
}

auto read_geometries(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<const ON_Geometry*> found;
    return values::require(request.record.get().m_hr.GetGeometryValues(request.slot, found) > 0, values::Rhino_error::missing).and_then([&] {
        return commit_copies(std::span{found}, [&](const ON_SimpleArray<ON_Geometry*>& copies) {
            values::deliver(request.receiver, copies);
            return std::expected<void, values::Rhino_error>{};
        });
    });
}

auto read_poly_edges(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<const ON_PolyEdgeHistory*> found;
    return values::require(request.record.get().m_hr.GetPolyEdgeValues(request.slot, found) > 0, values::Rhino_error::missing).transform([&] {
        const auto proxies = found | std::views::transform([](const ON_PolyEdgeHistory* edge) static {
            return edge->m_segment | std::views::transform([](const ON_CurveProxyHistory& segment) static {
                return rasm_rhino_curve_proxy{
                    .curve =
                        {.object = {.document = segment.m_curve_ref.m_rhino_doc_sn, .id = std::bit_cast<rasm_rhino_uuid>(segment.m_curve_ref.m_uuid)},
                            .component = std::bit_cast<rasm_rhino_component_index>(segment.m_curve_ref.m_component_index)},
                    .real_curve = std::bit_cast<rasm_rhino_interval>(segment.m_full_real_curve_domain),
                    .sub_curve = std::bit_cast<rasm_rhino_interval>(segment.m_sub_real_curve_domain),
                    .proxy = std::bit_cast<rasm_rhino_interval>(segment.m_proxy_curve_domain),
                    .segment_edge = std::bit_cast<rasm_rhino_interval>(segment.m_segment_edge_domain),
                    .segment_trim = std::bit_cast<rasm_rhino_interval>(segment.m_segment_trim_domain),
                    .reversed = segment.m_bReversed,
                    .reserved = {}
                };
            }) | std::ranges::to<std::vector>();
        }) | std::ranges::to<std::vector>();
        const auto rows = std::views::zip_transform(
                              [](const ON_PolyEdgeHistory* edge, const std::vector<rasm_rhino_curve_proxy>& segments) static {
                                  return rasm_rhino_poly_edge{
                                      .segments = segments.data(),
                                      .parameters = std::ranges::data(edge->m_t),
                                      .segment_count = segments.size(),
                                      .parameter_count = std::ranges::size(edge->m_t),
                                      .evaluation_mode = edge->m_evaluation_mode,
                                      .reserved = 0U
                                  };
                              },
                              found,
                              proxies)
                          | std::ranges::to<std::vector>();
        values::deliver(request.receiver, rows);
    });
}

auto read_subd_edge_chains(const Input_request& request) -> std::expected<void, values::Rhino_error> {
    ON_ClassArray<ON_SubDEdgeChain> found;
    return values::require(request.record.get().GetSubDEdgeChainValues(request.slot, found) > 0, values::Rhino_error::missing).transform([&] {
        const auto ids = found | std::views::transform([](const ON_SubDEdgeChain& chain) static {
            return chain.EdgeChain() | std::views::transform([](const ON_SubDEdgePtr& edge) static {
                const auto id = static_cast<std::int32_t>(edge.EdgeId());
                return edge.EdgeDirection() == 0U ? id : -id;
            }) | std::ranges::to<std::vector>();
        }) | std::ranges::to<std::vector>();
        const auto rows =
            std::views::zip_transform(
                [](const ON_SubDEdgeChain& chain, const std::vector<std::int32_t>& edges) static {
                    return rasm_rhino_subd_edge_chain{
                        .subd = {.document = CRhinoDoc::NullRuntimeSerialNumber, .id = std::bit_cast<rasm_rhino_uuid>(chain.PersistentSubDId())}, .edges = edges.data(), .count = edges.size()
                    };
                },
                found,
                ids)
            | std::ranges::to<std::vector>();
        values::deliver(request.receiver, rows);
    });
}

constexpr values::Correspondence readers{
    values::Row{.encoded = rasm_rhino_history_value_kind_geometries, .decoded = &read_geometries},
    values::Row{.encoded = rasm_rhino_history_value_kind_transforms, .decoded = &read_values<rasm_rhino_xform, ON_Xform, &ON_HistoryRecord::GetXformValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_bools, .decoded = &read_values<bool, bool, &ON_HistoryRecord::GetBoolValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_points, .decoded = &read_values<rasm_rhino_point, ON_3dPoint, &ON_HistoryRecord::GetPointValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_vectors, .decoded = &read_values<rasm_rhino_vector, ON_3dVector, &ON_HistoryRecord::GetVectorValues>},
    values::Row{.encoded = rasm_rhino_history_value_kind_colors, .decoded = &read_colors},
    values::Row{.encoded = rasm_rhino_history_value_kind_strings, .decoded = &read_strings},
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

auto edge_chain_of(const rasm_rhino_subd_edge_chain& row) -> std::expected<std::unique_ptr<const ON_SubDEdgeChain>, values::Rhino_error> {
    return values::build_from(
        [](const CRhinoSubDObject& object, std::span<const std::int32_t> ids) static {
            const ON_SubDRef subd{object.SubDRef()};
            return values::traverse(ids, [&subd](std::int32_t id) {
                return values::present(subd.SubD().EdgeFromId(static_cast<unsigned int>(std::abs(std::int64_t{id}))), values::Rhino_error::out_of_range).transform([id](const ON_SubDEdge& edge) {
                    return ON_SubDEdgePtr::Create(&edge, id < 0 ? 1U : 0U);
                });
            }).and_then([&](const std::vector<ON_SubDEdgePtr>& edges) {
                auto chain = std::make_unique<ON_SubDEdgeChain>();
                return values::require(chain->BeginEdgeChain(object.ModelObjectId(), subd, edges.data(), edges.size()) == edges.size(), values::Rhino_error::invalid).transform([&chain] {
                    return std::unique_ptr<const ON_SubDEdgeChain>{std::move(chain)};
                });
            });
        },
        values::object_of(row.subd).and_then([](const CRhinoObject& object) static { return values::as<CRhinoSubDObject>(object); }),
        values::elements_of(row.edges, row.count));
}

auto write_transforms(const Write_request& request) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<const ON_Xform*>(request.rows), request.count).and_then([&](std::span<const ON_Xform> transforms) {
        return values::require(request.history.get().SetXformValues(request.slot, static_cast<int>(transforms.size()), transforms.data()), values::Rhino_error::declined);
    });
}

auto write_geometries(const Write_request& request) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<const ON_Geometry* const*>(request.rows), request.count).and_then([&](std::span<const ON_Geometry* const> sources) {
        return commit_copies(
            sources, [&](const ON_SimpleArray<ON_Geometry*>& copies) { return values::require(request.history.get().SetGeometryValues(request.slot, copies), values::Rhino_error::declined); });
    });
}

auto write_poly_edges(const Write_request& request) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<const rasm_rhino_poly_edge*>(request.rows), request.count)
        .and_then([](std::span<const rasm_rhino_poly_edge> rows) static { return values::traverse(rows, poly_edge_of); })
        .and_then([&](const std::vector<ON_PolyEdgeHistory>& stated) {
            const auto documents = stated | std::views::transform(&ON_PolyEdgeHistory::m_segment) | std::views::join | std::views::transform([](const ON_CurveProxyHistory& segment) static {
                return segment.m_curve_ref.m_rhino_doc_sn;
            }) | std::ranges::to<std::vector>();
            return values::require(!documents.empty() && std::ranges::adjacent_find(documents, std::ranges::not_equal_to{}) == documents.end(), values::Rhino_error::invalid)
                .and_then([&] { return values::document_of(documents.front()); })
                .and_then([&](CRhinoDoc& doc) {
                    return values::traverse(stated, [&doc](const ON_PolyEdgeHistory& history) {
                        auto edge = std::make_unique<CRhinoPolyEdge>();
                        return values::require(edge->Create(doc, history), values::Rhino_error::invalid).transform([&edge] { return std::move(edge); });
                    }).and_then([&](const std::vector<std::unique_ptr<CRhinoPolyEdge>>& edges) {
                        return values::simple_array_of(edges, &std::unique_ptr<CRhinoPolyEdge>::get).and_then([&](const ON_SimpleArray<CRhinoPolyEdge*>& pointers) {
                            return values::require(request.history.get().SetPolyEdgeValues(doc, request.slot, pointers.Count(), pointers.Array()), values::Rhino_error::declined);
                        });
                    });
                });
        });
}

auto write_subd_edge_chains(const Write_request& request) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<const rasm_rhino_subd_edge_chain*>(request.rows), request.count)
        .and_then([](std::span<const rasm_rhino_subd_edge_chain> rows) static { return values::traverse(rows, edge_chain_of); })
        .and_then([&](const std::vector<std::unique_ptr<const ON_SubDEdgeChain>>& chains) {
            return values::simple_array_of(chains, &std::unique_ptr<const ON_SubDEdgeChain>::get).and_then([&](const ON_SimpleArray<const ON_SubDEdgeChain*>& pointers) {
                return values::require(request.history.get().SetSubDEdgeChainValues(request.slot, pointers), values::Rhino_error::declined);
            });
        });
}

constexpr values::Correspondence writers{
    values::Row{.encoded = rasm_rhino_history_value_kind_geometries, .decoded = &write_geometries},
    values::Row{.encoded = rasm_rhino_history_value_kind_transforms, .decoded = &write_transforms},
    values::Row{.encoded = rasm_rhino_history_value_kind_poly_edges, .decoded = &write_poly_edges},
    values::Row{.encoded = rasm_rhino_history_value_kind_subd_edge_chains, .decoded = &write_subd_edge_chains}
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_history_values_read(const void* record, rasm_rhino_history_value_kind kind, int32_t slot, rasm_rhino_rows values) noexcept {
    return values::boundary(
        [=](const auto&, const CRhinoHistoryRecord& source) {
            return readers.decode(kind).and_then([&](auto read) { return read(Input_request{.record = source, .slot = slot, .receiver = values}); });
        },
        values::borrowed(values.receive),
        values::borrowed(static_cast<const CRhinoHistoryRecord*>(record)));
}

extern "C" rasm_rhino_status rasm_rhino_history_values_write(void* record, rasm_rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count) noexcept {
    return values::boundary(
        [=](CRhinoHistory& history) {
            return values::require(std::in_range<int>(count), values::Rhino_error::out_of_range)
                .and_then([kind] { return values::enumerator_of(kind); })
                .and_then(
                    [](rasm_rhino_history_value_kind stated) static { return writers.decode(stated).transform_error([](values::Rhino_error) static { return values::Rhino_error::unsupported; }); })
                .and_then([&](auto write) { return write(Write_request{.history = history, .slot = slot, .rows = values, .count = count}); });
        },
        values::borrowed(static_cast<CRhinoHistory*>(record)));
}

}
