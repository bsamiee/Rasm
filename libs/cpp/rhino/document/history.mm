#include "rhino/document/history.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <charconv>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <system_error>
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

constexpr auto report_label(rhino_history_value_kind kind) noexcept -> std::string_view {
    switch (kind) {
        case rhino_history_value_kind_geometries: return "geometry value";
        case rhino_history_value_kind_transforms: return "xform value";
        case rhino_history_value_kind_bools: return "bool value";
        case rhino_history_value_kind_points: return "point value";
        case rhino_history_value_kind_vectors: return "vector value";
        case rhino_history_value_kind_colors: return "color value";
        case rhino_history_value_kind_strings: return "string value";
        case rhino_history_value_kind_poly_edges: return "polyedge value";
        case rhino_history_value_kind_subd_edge_chains: return "SubD edge chain value";
        case rhino_history_value_kind_obj_refs: return "objref value";
    }
    std::unreachable();
}

class Slot_probe final : public ON_TextLog {
public:
    enum class State : std::int32_t {
        absent,
        expecting_type,
        matched,
        mismatched
    };

    explicit Slot_probe(int target, std::string_view expected) noexcept
        : expected_{expected}, target_{target} {}

    auto state() const noexcept -> State { return state_; }

private:
    auto matches_id(std::span<const char> rest) const noexcept -> bool {
        const auto parse = [this, rest] noexcept {
            int parsed{};
            const auto [end, ec] = std::from_chars(rest.data(), std::to_address(rest.end()), parsed);
            return ec == std::errc{} && parsed == target_ && end != std::to_address(rest.end()) && *end == ':';
        };
        return !rest.empty() && parse();
    }

    auto consume(std::span<const char> text) noexcept -> void {
        constexpr std::string_view prefix{"Value ID "};
        const int indent = IndentCount();
        const auto is_space = [](char unit) static noexcept { return unit == ' ' || unit == '\t' || unit == '\r' || unit == '\n'; };
        const auto leading = static_cast<std::size_t>(std::ranges::distance(text.begin(), std::ranges::find_if_not(text, is_space)));
        const auto trimmed = text.subspan(leading);
        const auto matches_header = [&] noexcept {
            return trimmed.size() >= prefix.size() && std::ranges::equal(trimmed.first(prefix.size()), prefix) && matches_id(trimmed.subspan(prefix.size()));
        };
        const auto matches_label = [&] noexcept { return trimmed.size() >= expected_.size() && std::ranges::equal(trimmed.first(expected_.size()), expected_); };
        state_ = trimmed.empty()                                             ? state_
                 : state_ == State::absent && indent == 0 && matches_header() ? State::expecting_type
                 : state_ == State::expecting_type && indent == 0             ? State::mismatched
                 : state_ == State::expecting_type && indent == 1             ? (matches_label() ? State::matched : State::mismatched)
                                                                              : state_;
    }

    auto AppendText(const char* _Nullable text) -> void override {
        const std::string_view view = (state_ == State::absent || state_ == State::expecting_type) && text != nullptr ? std::string_view{text} : std::string_view{};
        consume(view);
    }

    auto AppendText(const wchar_t* _Nullable text) -> void override {
        const std::wstring_view view = (state_ == State::absent || state_ == State::expecting_type) && text != nullptr ? std::wstring_view{text} : std::wstring_view{};
        const auto is_space = [](wchar_t unit) static noexcept { return unit == L' ' || unit == L'\t' || unit == L'\r' || unit == L'\n'; };
        const auto leading = static_cast<std::size_t>(std::ranges::distance(view.begin(), std::ranges::find_if_not(view, is_space)));
        const auto trimmed = view.substr(leading);
        std::array<char, 40> ascii{};
        const std::size_t length = std::min(trimmed.size(), ascii.size());
        std::ranges::transform(trimmed.substr(0UZ, length), ascii.begin(), [](wchar_t unit) static noexcept { return static_cast<std::uint32_t>(unit) <= 0x7FU ? static_cast<char>(unit) : '\0'; });
        consume(std::span{ascii}.first(length));
    }

    std::string_view expected_;
    int target_;
    State state_{State::absent};
};

auto probe_slot(const ON_HistoryRecord& record, int slot, std::string_view expected) -> Slot_probe::State {
    const auto inspect = [&record, slot, expected] {
        Slot_probe probe{slot, expected};
        const int listed = record.ValueReport(probe);
        return listed > 0 ? probe.state() : Slot_probe::State::absent;
    };
    return record.m_value.Count() > 0 ? inspect() : Slot_probe::State::absent;
}

auto record_index_of(const CRhinoDoc& doc, const ON_UUID& id) -> std::expected<std::int32_t, values::Rhino_error> {
    const auto& table = doc.m_history_record_table;
    const auto indices = std::views::indices(std::max(0, table.HistoryRecordCount()));
    const auto found = std::ranges::find_if(indices, [&table, &id](int index) {
        const auto entry = values::borrowed(table[index]);
        return entry && entry->HistoryRecordId() == id;
    });
    return found == std::ranges::end(indices) ? std::unexpected{values::Rhino_error::missing} : std::expected<std::int32_t, values::Rhino_error>{*found};
}

auto record_at(const CRhinoDoc& doc, std::int32_t index) -> std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error> {
    const auto& table = doc.m_history_record_table;
    return values::require(index >= 0 && index < table.HistoryRecordCount(), values::Rhino_error::out_of_range)
        .and_then([&table, index] { return values::present(table[index], values::Rhino_error::missing); });
}

auto record_of(const CRhinoDoc& doc, const ON_UUID& id) -> std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error> {
    return record_index_of(doc, id).and_then([&doc](std::int32_t index) { return record_at(doc, index); });
}

template <typename Source, typename Found>
auto values_at(const ON_HistoryRecord& record, const Source& source, int slot, rhino_history_value_kind kind, int (Source::*get)(int, Found&) const) -> std::expected<Found, values::Rhino_error> {
    Found found{};
    const int count = std::invoke(get, source, slot, found);
    const auto resolve_empty = [&] -> std::expected<Found, values::Rhino_error> {
        switch (probe_slot(record, slot, report_label(kind))) {
            case Slot_probe::State::matched: return std::move(found);
            case Slot_probe::State::mismatched:
            case Slot_probe::State::expecting_type: return std::unexpected{values::Rhino_error::mismatched};
            case Slot_probe::State::absent: return std::unexpected{values::Rhino_error::missing};
        }
        std::unreachable();
    };
    return count > 0 ? std::expected<Found, values::Rhino_error>{std::move(found)} : resolve_empty();
}

auto deliver_nested(const rhino_rows& receiver, const std::ranges::sized_range auto& found, auto own, auto row) -> std::expected<void, values::Rhino_error> {
    return values::traverse(found, own).transform([&](const auto& owned) { values::deliver(receiver, std::views::zip_transform(row, found, owned) | std::ranges::to<std::vector>()); });
}

template <rhino_history_value_kind Kind, typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const>
    requires values::Same_layout<Encoded, Native>
auto read_values(const CRhinoHistoryRecord& record, int slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(record.m_hr, record.m_hr, slot, Kind, Get).transform([&receiver](const ON_SimpleArray<Native>& found) { values::deliver(receiver, found); });
}

template <rhino_history_value_kind Kind, auto Get, auto Encode>
auto read_encoded(const CRhinoHistoryRecord& record, int slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(record.m_hr, record.m_hr, slot, Kind, Get).transform([&receiver](const auto& found) {
        values::Text_rows texts;
        values::deliver(receiver, found | std::views::transform(std::bind_back(Encode, std::ref(texts))) | std::ranges::to<std::vector>());
    });
}

auto read_geometries(const CRhinoHistoryRecord& record, int slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(record.m_hr, record.m_hr, slot, rhino_history_value_kind_geometries, &ON_HistoryRecord::GetGeometryValues).and_then([&receiver](const ON_SimpleArray<const ON_Geometry*>& found) {
        return commit_copies(std::span{found}, [&receiver](const ON_SimpleArray<ON_Geometry*>& copies) {
            values::deliver(receiver, copies);
            return std::expected<void, values::Rhino_error>{};
        });
    });
}

auto read_poly_edges(const CRhinoHistoryRecord& record, int slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(record.m_hr, record.m_hr, slot, rhino_history_value_kind_poly_edges, &ON_HistoryRecord::GetPolyEdgeValues)
        .and_then([&record, &receiver](const ON_SimpleArray<const ON_PolyEdgeHistory*>& found) {
            return deliver_nested(
                receiver,
                found,
                [document = record.Document().RuntimeSerialNumber()](const ON_PolyEdgeHistory* edge) {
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

auto read_subd_edge_chains(const CRhinoHistoryRecord& record, int slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(record.m_hr, record, slot, rhino_history_value_kind_subd_edge_chains, &CRhinoHistoryRecord::GetSubDEdgeChainValues)
        .and_then([&record, &receiver](const ON_ClassArray<ON_SubDEdgeChain>& found) {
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
                [document = record.Document().RuntimeSerialNumber()](const ON_SubDEdgeChain& chain, const std::vector<std::int32_t>& edges) {
                    return rhino_subd_edge_chain{
                        .subd = {.document = document, .id = std::bit_cast<rhino_uuid>(chain.PersistentSubDId())}, .reserved = 0U, .edges = edges.data(), .count = edges.size()
                    };
                });
        });
}

auto read_obj_refs(const CRhinoHistoryRecord& record, int slot, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values_at(record.m_hr, record, slot, rhino_history_value_kind_obj_refs, &CRhinoHistoryRecord::GetRhinoObjRefList).transform([&receiver](const ON_ClassArray<CRhinoObjRef>& found) {
        values::deliver(receiver, found | std::views::transform(values::component_of) | std::ranges::to<std::vector>());
    });
}

constexpr values::Correspondence readers{
    values::Row{.encoded = rhino_history_value_kind_geometries, .decoded = &read_geometries},
    values::Row{.encoded = rhino_history_value_kind_transforms, .decoded = &read_values<rhino_history_value_kind_transforms, rhino_xform, ON_Xform, &ON_HistoryRecord::GetXformValues>},
    values::Row{.encoded = rhino_history_value_kind_bools, .decoded = &read_values<rhino_history_value_kind_bools, bool, bool, &ON_HistoryRecord::GetBoolValues>},
    values::Row{.encoded = rhino_history_value_kind_points, .decoded = &read_values<rhino_history_value_kind_points, rhino_point, ON_3dPoint, &ON_HistoryRecord::GetPointValues>},
    values::Row{.encoded = rhino_history_value_kind_vectors, .decoded = &read_values<rhino_history_value_kind_vectors, rhino_vector, ON_3dVector, &ON_HistoryRecord::GetVectorValues>},
    values::Row{
        .encoded = rhino_history_value_kind_colors,
        .decoded = &read_encoded<rhino_history_value_kind_colors, &ON_HistoryRecord::GetColorValues,
            [](const ON_Color& color, values::Text_rows&) static { return rhino_color{.argb = values::argb_of(color)}; }>
    },
    values::Row{
        .encoded = rhino_history_value_kind_strings,
        .decoded = &read_encoded<rhino_history_value_kind_strings, &ON_HistoryRecord::GetStringValues,
            [](const ON_wString& text, values::Text_rows& texts) static { return texts.view(text); }>
    },
    values::Row{.encoded = rhino_history_value_kind_poly_edges, .decoded = &read_poly_edges},
    values::Row{.encoded = rhino_history_value_kind_subd_edge_chains, .decoded = &read_subd_edge_chains},
    values::Row{.encoded = rhino_history_value_kind_obj_refs, .decoded = &read_obj_refs}
};

// --- [WRITES]

auto poly_edge_of(const rhino_poly_edge& row) -> std::expected<ON_PolyEdgeHistory, values::Rhino_error> {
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
        values::require(std::in_range<int>(row.segment_count), values::Rhino_error::out_of_range).and_then([&] { return values::elements_of(row.segments, row.segment_count); }),
        values::require(std::in_range<int>(row.parameter_count), values::Rhino_error::out_of_range).and_then([&] { return values::elements_of(row.parameters, row.parameter_count); }));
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
    return values::traverse(rows, values::terminated_text).and_then([&](const std::vector<ON_wString>& texts) {
        const auto units = texts | std::ranges::to<std::vector<const wchar_t*>>();
        return write_values<const wchar_t*, &CRhinoHistory::SetStringValues>(history, slot, units);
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
                    return values::simple_array_of(edges, &std::unique_ptr<CRhinoPolyEdge>::get).and_then([&](const ON_SimpleArray<CRhinoPolyEdge*>& pointers) {
                        return values::require(history.SetPolyEdgeValues(doc, slot, pointers.Count(), pointers.Array()), values::Rhino_error::declined);
                    });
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

// --- [RESULTS]

template <typename Object, typename Geometry>
auto replace_result(CRhinoObjectPair& result, const Geometry& geometry, std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>> attributes,
    std::predicate<Object&, const Geometry&> auto set) -> std::expected<void, values::Rhino_error> {
    const auto effective = attributes.or_else([&result] {
        return values::borrowed(result.m_object[0]).transform([](const CRhinoObject& existing) static { return std::reference_wrapper<const ON_3dmObjectAttributes>{existing.Attributes()}; });
    });
    auto object = effective ? std::make_unique<Object>(effective->get()) : std::make_unique<Object>();
    return values::require(std::invoke(set, *object, geometry), values::Rhino_error::invalid).transform([&] {
        const std::unique_ptr<CRhinoObject> replaced{std::exchange(result.m_object[1], object.release())};
    });
}

template <typename Object, typename Geometry>
auto replace_dimension(CRhinoObjectPair& result, const Geometry& geometry, std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>> attributes)
    -> std::expected<void, values::Rhino_error> {
    return replace_result<Object>(result, geometry, attributes, [](Object& object, const Geometry& source) static {
        object.SetDimension(&source);
        return object.GetDimension() != nullptr;
    });
}

auto replace_history_result(CRhinoObjectPair& result, const ON_Geometry& geometry, std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>> attributes)
    -> std::expected<void, values::Rhino_error> {
    const auto preserve_captives = [&](const ON_MorphControl& replacement) {
        const auto original = values::borrowed(CRhinoMorphControl::Cast(result.m_object[0])).and_then([](const CRhinoMorphControl& object) static { return values::borrowed(object.Control()); });
        ON_MorphControl staged{replacement};
        staged.m_captive_id = original ? original->m_captive_id : ON_UuidList{};
        return replace_result<CRhinoMorphControl>(result, staged, attributes, [](CRhinoMorphControl& object, const ON_MorphControl& control) static { return object.SetControl(control); });
    };
    return values::borrowed(ON_ClippingPlaneSurface::Cast(&geometry))
        .transform([&](const ON_ClippingPlaneSurface& clip) {
            return replace_result<CRhinoClippingPlaneObject>(
                result, clip, attributes, [](CRhinoClippingPlaneObject& object, const ON_ClippingPlaneSurface& source) static { return object.SetClippingPlaneSurface(source); });
        })
        .or_else([&] {
            return values::borrowed(ON_DetailView::Cast(&geometry)).transform([&](const ON_DetailView& detail) {
                return replace_result<CRhinoDetailViewObject>(
                    result, detail, attributes, [](CRhinoDetailViewObject& object, const ON_DetailView& source) static { return object.SetDetailView(source); });
            });
        })
        .or_else([&] { return values::borrowed(ON_MorphControl::Cast(&geometry)).transform(preserve_captives); })
        .or_else([&] {
            return values::borrowed(ON_NurbsCage::Cast(&geometry)).transform([&](const ON_NurbsCage& cage) {
                return replace_result<CRhinoCageObject>(result, cage, attributes, [](CRhinoCageObject& object, const ON_NurbsCage& source) static { return object.SetCage(source); });
            });
        })
        .or_else([&] { return values::borrowed(ON_Centermark::Cast(&geometry)).transform([&](const ON_Centermark& mark) { return replace_dimension<CRhinoCentermark>(result, mark, attributes); }); })
        .or_else([&] {
            return values::borrowed(ON_DimOrdinate::Cast(&geometry)).transform([&](const ON_DimOrdinate& dimension) {
                return replace_dimension<CRhinoDimOrdinate>(result, dimension, attributes);
            });
        })
        .or_else([&] {
            return ON_Light::Cast(&geometry) != nullptr ? std::optional<std::expected<void, values::Rhino_error>>{std::unexpected{values::Rhino_error::unsupported}} : std::nullopt;
        })
        .value_or(std::unexpected{values::Rhino_error::mismatched});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_history_record_find(uint32_t document, rhino_uuid record, int32_t* table_index) noexcept {
    return values::boundary(values::borrowed(table_index), [document, id = std::bit_cast<ON_UUID>(record)] {
        return document_at(document).and_then([&id](const CRhinoDoc& found) { return record_index_of(found, id); });
    });
}

extern "C" rhino_status rhino_history_values_read(uint32_t document, rhino_uuid record, rhino_history_value_kind kind, int32_t slot, rhino_rows values) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from([&](const CRhinoHistoryRecord& source, auto read) { return read(source, slot, receiver); },
                document_at(document).and_then([id = std::bit_cast<ON_UUID>(record)](const CRhinoDoc& found) { return record_of(found, id); }),
                readers.decode(kind));
        },
        values::receiver_of(values));
}

extern "C" rhino_status rhino_history_values_read_at(uint32_t document, int32_t table_index, rhino_history_value_kind kind, int32_t slot, rhino_rows values) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from([&](const CRhinoHistoryRecord& source, auto read) { return read(source, slot, receiver); },
                document_at(document).and_then([table_index](const CRhinoDoc& found) { return record_at(found, table_index); }),
                readers.decode(kind));
        },
        values::receiver_of(values));
}

extern "C" rhino_status rhino_history_values_write(void* record, rhino_history_value_kind kind, int32_t slot, const void* _Nullable values, size_t count) noexcept {
    return values::boundary(
        [=](CRhinoHistory& history) {
            const auto write = [&]<typename Element>(std::expected<void, values::Rhino_error> (*apply)(CRhinoHistory&, int, std::span<const Element>)) {
                return values::elements_of(static_cast<const Element*>(values), count).and_then(std::bind_front(apply, std::ref(history), slot));
            };
            const auto write_on_main = [&](auto apply) { return values::require_main_thread().and_then([&] { return write(apply); }); };
            return values::require(std::in_range<int>(count), values::Rhino_error::out_of_range).and_then([&] {
                return values::visit_enumerator(kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rhino_history_value_kind_geometries>) { return write(write_geometries); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_transforms>) { return write(write_values<ON_Xform, &CRhinoHistory::SetXformValues>); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_bools>) { return write(write_values<bool, &CRhinoHistory::SetBoolValues>); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_points>) { return write(write_values<ON_3dPoint, &CRhinoHistory::SetPointValues>); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_vectors>) { return write(write_values<ON_3dVector, &CRhinoHistory::SetVectorValues>); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_colors>) { return write(write_colors); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_strings>) { return write(write_strings); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_poly_edges>) { return write_on_main(write_poly_edges); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_subd_edge_chains>) { return write_on_main(write_subd_edge_chains); },
                        [&](magic_enum::enum_constant<rhino_history_value_kind_obj_refs>) { return write_on_main(write_obj_refs); }
                    });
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
            return document_at(document)
                .and_then([&id](const CRhinoDoc& found) { return record_of(found, id); })
                .and_then([&antecedent_receiver, &descendant_receiver](const CRhinoHistoryRecord& found) {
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
            return values::visit_enumerator(disposition,
                values::Overloaded{
                    [](magic_enum::enum_constant<rhino_broken_count_kept>) static {
                        return values::present(RhinoHistoryManager(), values::Rhino_error::missing).transform(&CRhinoHistoryManager::BrokenRecordCount);
                    },
                    [](magic_enum::enum_constant<rhino_broken_count_zeroed>) static {
                        return values::present(RhinoHistoryManager(), values::Rhino_error::missing).transform([](CRhinoHistoryManager& manager) static {
                            const std::int32_t broken{manager.BrokenRecordCount()};
                            manager.ZeroBrokenRecordCounter();
                            return broken;
                        });
                    }
                });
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
            return values::require_main_thread()
                .and_then([&] { return values::require(index >= 0 && index < pairs.Count(), values::Rhino_error::out_of_range); })
                .and_then([&] {
                    return values::build_from(
                        [&](const ON_Geometry& held, const std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>>& stated) { return replace_history_result(pairs[index], held, stated); },
                        values::as<ON_Geometry>(geometry),
                        values::decode_optional(
                            values::borrowed(static_cast<const ON_Object*>(attributes)), [](const ON_Object& held) static { return values::as<ON_3dmObjectAttributes>(held); }));
                });
        },
        values::borrowed(static_cast<ON_SimpleArray<CRhinoObjectPair>*>(results)));
}

}
