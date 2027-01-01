#include "history.h"

#include <algorithm>
#include <bit>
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
#include "rhino/threads.hxx"

#include "documents.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::document {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

class Slot_report final : public ON_TextLog {
public:
    Slot_report(int id, std::string_view label)
        : heading_{std::format("Value ID {}:", id)}, label_{label} {}

    auto result() const -> std::expected<void, values::Rhino_error> { return result_; }

protected:
    auto AppendText(const char* text) -> void override {
        const std::string_view chunk{text};
        const int depth = IndentCount();
        const bool heading = depth == 0 && chunk == heading_;
        const bool kind = depth == 1 && awaiting_label_ && chunk.find_first_not_of("\r\n\t ") != std::string_view::npos;
        const auto matched = heading || kind ? std::optional{kind && chunk == label_} : std::nullopt;
        std::ranges::for_each(matched, [this](bool correct) { result_ = require(correct, values::Rhino_error::mismatched); });
        awaiting_label_ = heading || (awaiting_label_ && !kind && (depth != 0 || chunk == "\n"));
    }

    auto AppendText(const wchar_t*) -> void override {}

private:
    std::string heading_;
    std::string_view label_;
    std::expected<void, values::Rhino_error> result_{std::unexpect, values::Rhino_error::missing};
    bool awaiting_label_{};
};

struct Value_kind {
    std::string_view label;
    std::expected<void, values::Rhino_error> (*read)(const CRhinoHistoryRecord&, int, std::string_view, const rhino_rows&);
    std::expected<void, values::Rhino_error> (*write)(CRhinoHistory&, int, const void* _Nullable, std::size_t, std::int32_t&);
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr auto geometry_copy = [](const ON_Geometry* source) static {
    return present(source, values::Rhino_error::invalid).and_then([](const ON_Geometry& held) static { return values::adopt(std::unique_ptr<ON_Geometry>{held.Duplicate()}); });
};

// --- [READS]

auto answer_nested(const rhino_rows& receiver, const std::ranges::sized_range auto& found, auto own, auto row) -> std::expected<void, values::Rhino_error> {
    return traverse(found, own).and_then([&](const auto& owned) { return values::answer(receiver, std::views::zip_transform(row, found, owned) | std::ranges::to<std::vector>()); });
}

auto answer_poly_edges(std::uint32_t document, const rhino_rows& receiver, const ON_SimpleArray<const ON_PolyEdgeHistory*>& found) -> std::expected<void, values::Rhino_error> {
    return answer_nested(
        receiver,
        found,
        [document](const ON_PolyEdgeHistory* edge) {
            return present(edge, values::Rhino_error::invalid).transform([document](const ON_PolyEdgeHistory& held) {
                auto segments = held.m_segment | std::views::transform([document](const ON_CurveProxyHistory& segment) {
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
                return std::pair{std::move(segments), held.m_t | std::ranges::to<std::vector>()};
            });
        },
        [](const ON_PolyEdgeHistory* edge, const auto& owned) static {
            const auto& [segments, parameters] = owned;
            return rhino_poly_edge{
                .segments = segments.data(),
                .parameters = parameters.data(),
                .segment_count = segments.size(),
                .parameter_count = parameters.size(),
                .evaluation_mode = edge->m_evaluation_mode,
                .reserved = 0U
            };
        });
}

auto answer_subd_edge_chains(std::uint32_t document, const rhino_rows& receiver, const ON_ClassArray<ON_SubDEdgeChain>& found) -> std::expected<void, values::Rhino_error> {
    return answer_nested(
        receiver,
        found,
        [](const ON_SubDEdgeChain& chain) static {
            return traverse(chain.EdgeChain(), [](const ON_SubDEdgePtr& edge) static {
                const auto id = static_cast<std::int64_t>(edge.EdgeId());
                const auto directed = edge.EdgeDirection() == 0U ? id : -id;
                return require(std::in_range<std::int32_t>(directed), values::Rhino_error::out_of_range).transform([directed] { return static_cast<std::int32_t>(directed); });
            });
        },
        [document](const ON_SubDEdgeChain& chain, const std::vector<std::int32_t>& edges) {
            return rhino_subd_edge_chain{.subd = {.document = document, .id = std::bit_cast<rhino_uuid>(chain.PersistentSubDId())}, .reserved = 0U, .edges = edges.data(), .count = edges.size()};
        });
}

template <typename Source, typename Found>
auto read_values(const CRhinoHistoryRecord& record, int id, std::string_view label, const rhino_rows& receiver, int (Source::*get)(int, Found&) const) -> std::expected<void, values::Rhino_error> {
    Found found{};
    const int count = std::invoke(get, std::get<const Source&>(std::tie(record, record.m_hr)), id, found);
    const auto report = [&] {
        Slot_report log{id, label};
        record.m_hr.ValueReport(log);
        return log.result();
    };
    const data::outcomes::Overloaded answer{
        [&receiver](const ON_ClassArray<ON_wString>& texts) { return values::answer_texts(receiver, texts); },
        [&receiver](const ON_SimpleArray<const ON_Geometry*>& shapes) {
            return traverse(std::span{shapes}, geometry_copy).and_then([&receiver](auto copies) { return values::answer(receiver, std::move(copies)); });
        },
        [&receiver](const ON_SimpleArray<ON_Color>& colors) {
            const auto encode = [](const ON_Color& color) static { return rhino_color{.argb = values::argb_of(color)}; };
            return values::answer(receiver, colors | std::views::transform(encode) | std::ranges::to<std::vector>());
        },
        [&receiver](const ON_ClassArray<CRhinoObjRef>& refs) { return values::answer(receiver, std::bit_cast<std::uintptr_t>(&refs)); },
        [&](const ON_SimpleArray<const ON_PolyEdgeHistory*>& edges) { return answer_poly_edges(record.Document().RuntimeSerialNumber(), receiver, edges); },
        [&](const ON_ClassArray<ON_SubDEdgeChain>& chains) { return answer_subd_edge_chains(record.Document().RuntimeSerialNumber(), receiver, chains); },
        [&receiver]<typename Native>(const ON_SimpleArray<Native>& rows) { return values::answer(receiver, rows); }
    };
    return require(count > 0, report).and_then([&] { return answer(found); });
}

// --- [WRITES]

auto set_poly_edge(const rhino_poly_edge& row, ON_PolyEdgeHistory& edge) -> std::expected<void, values::Rhino_error> {
    return build_from(
        [&](std::span<const rhino_curve_proxy> segments, std::span<const double> parameters) {
            edge.m_evaluation_mode = row.evaluation_mode;
            const auto append = [&edge](const rhino_curve_proxy& stated) {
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
            };
            return values::assign_range(edge.m_t, parameters)
                .and_then([&] { return require(segments.empty() || edge.m_segment.Reserve(segments.size()) != nullptr, values::Rhino_error::out_of_memory); })
                .transform([&] { std::ranges::for_each(segments, append); });
        },
        values::bounded_count<int>(row.segment_count).and_then([&row](int) { return values::elements_of(row.segments, row.segment_count); }),
        values::elements_of(row.parameters, row.parameter_count));
}

auto set_edge_chain(const rhino_subd_edge_chain& row, ON_SubDEdgeChain& chain) -> std::expected<const ON_SubDEdgeChain*, values::Rhino_error> {
    return build_from(
        [&chain](const CRhinoSubDObject& object, std::span<const std::int32_t> ids) {
            const ON_SubDRef subd{object.SubDRef()};
            return traverse(ids, [&subd](std::int32_t id) {
                return present(subd.SubD().EdgeFromId(static_cast<unsigned int>(std::abs(std::int64_t{id}))), values::Rhino_error::out_of_range).transform([id](const ON_SubDEdge& edge) {
                    return ON_SubDEdgePtr::Create(&edge, id < 0 ? 1U : 0U);
                });
            }).and_then([&](const std::vector<ON_SubDEdgePtr>& edges) {
                return require(chain.BeginEdgeChain(object.ModelObjectId(), subd, edges.data(), edges.size()) == edges.size(), values::Rhino_error::invalid)
                    .transform([&chain] -> const ON_SubDEdgeChain* { return &chain; });
            });
        },
        values::object_of(row.subd).and_then([](const CRhinoObject& object) static { return values::as<CRhinoSubDObject>(object); }),
        values::elements_of(row.edges, row.count));
}

template <typename Native, bool (CRhinoHistory::*Set)(int, int, const Native*)>
auto write_values(CRhinoHistory& history, int slot, std::span<const Native> rows, std::int32_t&) -> std::expected<void, values::Rhino_error> {
    return require(std::invoke(Set, history, slot, static_cast<int>(rows.size()), rows.data()), values::Rhino_error::declined);
}

auto write_colors(CRhinoHistory& history, int slot, std::span<const rhino_color> rows, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto colors = rows | std::views::transform(values::color_of) | std::ranges::to<std::vector>();
    return write_values<ON_Color, &CRhinoHistory::SetColorValues>(history, slot, colors, refused);
}

auto write_strings(CRhinoHistory& history, int slot, std::span<const rhino_text> rows, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    ON_ClassArray<ON_wString> texts{rows.size()};
    const auto append = [&texts](const rhino_text& row) { return values::terminated_text(row).transform([&texts](const ON_wString& text) { texts.Append(text); }); };
    return require(std::cmp_greater_equal(texts.Capacity(), rows.size()), values::Rhino_error::out_of_memory).and_then([&] { return each(rows, append, values::naming(refused)); }).and_then([&] {
        return require(history.SetStringValues(slot, texts), values::Rhino_error::declined);
    });
}

auto write_geometries(CRhinoHistory& history, int slot, std::span<const ON_Geometry* const> sources, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    return traverse(sources, geometry_copy, values::naming(refused)).and_then([&](auto copies) {
        return values::simple_array_of(copies, &std::unique_ptr<ON_Geometry>::get)
            .and_then([&](const ON_SimpleArray<ON_Geometry*>& rows) { return require(history.SetGeometryValues(slot, rows), values::Rhino_error::declined); })
            .transform([&] { std::ranges::for_each(copies, &std::unique_ptr<ON_Geometry>::release); });
    });
}

auto write_poly_edges(CRhinoHistory& history, int slot, std::span<const rhino_poly_edge> rows, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    std::vector<ON_PolyEdgeHistory> stated(rows.size());
    return each(
        std::views::zip(rows, stated), [](auto pair) static { return std::apply(set_poly_edge, pair); }, values::naming(refused))
        .and_then([&] {
            const auto documents = stated | std::views::transform(&ON_PolyEdgeHistory::m_segment) | std::views::join | std::views::transform([](const ON_CurveProxyHistory& segment) static {
                return segment.m_curve_ref.m_rhino_doc_sn;
            });
            return require(!std::ranges::empty(documents) && std::ranges::adjacent_find(documents, std::ranges::not_equal_to{}) == std::ranges::end(documents), values::Rhino_error::invalid)
                .and_then([&] { return values::document_of(*std::ranges::begin(documents)); })
                .and_then([&](CRhinoDoc& doc) {
                    std::vector<CRhinoPolyEdge> edges(stated.size());
                    const auto create = [&doc](auto pair) {
                        auto& [edge, description] = pair;
                        return edge.Create(doc, description) ? std::expected<const CRhinoPolyEdge*, values::Rhino_error>{&edge} : std::unexpected{values::Rhino_error::invalid};
                    };
                    return traverse(std::views::zip(edges, stated), create, values::naming(refused)).and_then([&](const std::vector<const CRhinoPolyEdge*>& pointers) {
                        return require(history.SetPolyEdgeValues(doc, slot, static_cast<int>(pointers.size()), pointers.data()), values::Rhino_error::declined);
                    });
                });
        });
}

auto write_subd_edge_chains(CRhinoHistory& history, int slot, std::span<const rhino_subd_edge_chain> rows, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    std::vector<ON_SubDEdgeChain> chains(rows.size());
    return values::simple_array_of(
        std::views::zip(rows, chains), [](auto pair) static { return std::apply(set_edge_chain, pair); }, values::naming(refused))
        .and_then([&](const ON_SimpleArray<const ON_SubDEdgeChain*>& pointers) { return require(history.SetSubDEdgeChainValues(slot, pointers), values::Rhino_error::declined); });
}

// --- [RECORDS]

auto record_of(const ON_UUID& id, const CRhinoDoc& doc) -> std::expected<std::reference_wrapper<const CRhinoHistoryRecord>, values::Rhino_error> {
    [[clang::no_destroy]] static constinit int latest{};
    const auto& table = doc.m_history_record_table;
    const auto count = std::max(0, table.HistoryRecordCount());
    const auto first = std::clamp(latest, 0, count);
    auto records = std::views::concat(std::views::iota(first, count), std::views::indices(first)) | std::views::transform([&table](int index) { return borrowed(table[index]); }) | std::views::join;
    return present(data::outcomes::find(records, id, &CRhinoHistoryRecord::HistoryRecordId), values::Rhino_error::missing).transform([](const CRhinoHistoryRecord& record) static {
        latest = record.RecordIndex();
        return std::cref(record);
    });
}

auto links_in(const CRhinoDoc& doc) -> std::vector<rhino_history_link> {
    CRhinoObjectIterator objects{doc, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
    const auto links = [](const CRhinoObject& object) static {
        return borrowed(object.HistoryRecord()) | std::views::transform([&object](const CRhinoHistoryRecord& record) {
            const auto& ids = record.m_hr.m_antecedents;
            return std::views::counted(ids.Array(), ids.Count()) | std::views::transform([descendant = values::identity_of(object).id, reference = object.IsReference()](const ON_UUID& id) {
                return rhino_history_link{.antecedent = std::bit_cast<rhino_uuid>(id), .descendant = descendant, .reference = reference, .reserved = {}};
            });
        }) | std::views::join;
    };
    return values::objects_in(objects) | std::views::transform(links) | std::views::join | std::ranges::to<std::vector>();
}

template <typename Element, auto Get, std::expected<void, values::Rhino_error> (*Write)(CRhinoHistory&, int, std::span<const Element>, std::int32_t&)>
consteval auto value_kind(std::string_view label) -> Value_kind {
    return {
        .label = label,
        .read = [](const CRhinoHistoryRecord& record, int id, std::string_view kind, const rhino_rows& receiver) static { return read_values(record, id, kind, receiver, Get); },
        .write =
            [](CRhinoHistory& history, int slot, const void* _Nullable first, std::size_t count, std::int32_t& refused) static {
                constexpr bool uses_document = data::outcomes::One_of<Element, rhino_poly_edge, rhino_subd_edge_chain>;
                return (uses_document ? values::require_main_thread() : data::outcomes::all<values::Rhino_error>())
                    .and_then([&] { return values::elements_of(static_cast<const Element*>(first), count); })
                    .and_then([&](std::span<const Element> rows) { return Write(history, slot, rows, refused); });
            }
    };
}

template <typename Encoded, typename Native, int (ON_HistoryRecord::*Get)(int, ON_SimpleArray<Native>&) const, bool (CRhinoHistory::*Set)(int, int, const Native*)>
    requires values::Same_layout<Encoded, Native>
consteval auto native_kind(std::string_view label) -> Value_kind {
    return value_kind<Native, Get, &write_values<Native, Set>>(label);
}

constexpr values::Correspondence value_kinds{
    values::Row{.encoded = rhino_history_value_kind_geometries, .decoded = value_kind<const ON_Geometry*, &ON_HistoryRecord::GetGeometryValues, &write_geometries>("geometry value")},
    values::Row{.encoded = rhino_history_value_kind_transforms, .decoded = native_kind<rhino_xform, ON_Xform, &ON_HistoryRecord::GetXformValues, &CRhinoHistory::SetXformValues>("xform value")},
    values::Row{.encoded = rhino_history_value_kind_bools, .decoded = native_kind<bool, bool, &ON_HistoryRecord::GetBoolValues, &CRhinoHistory::SetBoolValues>("bool value")},
    values::Row{.encoded = rhino_history_value_kind_points, .decoded = native_kind<rhino_point, ON_3dPoint, &ON_HistoryRecord::GetPointValues, &CRhinoHistory::SetPointValues>("point value")},
    values::Row{.encoded = rhino_history_value_kind_vectors, .decoded = native_kind<rhino_vector, ON_3dVector, &ON_HistoryRecord::GetVectorValues, &CRhinoHistory::SetVectorValues>("vector value")},
    values::Row{.encoded = rhino_history_value_kind_colors, .decoded = value_kind<rhino_color, &ON_HistoryRecord::GetColorValues, &write_colors>("color value")},
    values::Row{.encoded = rhino_history_value_kind_strings, .decoded = value_kind<rhino_text, &ON_HistoryRecord::GetStringValues, &write_strings>("string value")},
    values::Row{.encoded = rhino_history_value_kind_poly_edges, .decoded = value_kind<rhino_poly_edge, &ON_HistoryRecord::GetPolyEdgeValues, &write_poly_edges>("polyedge value")},
    values::Row{
        .encoded = rhino_history_value_kind_subd_edge_chains,
        .decoded = value_kind<rhino_subd_edge_chain, &CRhinoHistoryRecord::GetSubDEdgeChainValues, &write_subd_edge_chains>("SubD edge chain value")
    }
};

}

extern "C" rhino_status rhino_history_values_read(uint32_t document, rhino_uuid record, rhino_history_value_kind kind, int32_t value_id, rhino_rows values) noexcept {
    return values::boundary(
        [=, id = std::bit_cast<ON_UUID>(record)](const rhino_rows& receiver) {
            return values::document_of(document).and_then(std::bind_front(record_of, id)).and_then([&](const CRhinoHistoryRecord& held) {
                return kind == rhino_history_value_kind_obj_refs ? read_values(held, value_id, "objref value", receiver, &CRhinoHistoryRecord::GetRhinoObjRefList)
                                                                 : value_kinds.decode(kind).and_then([&](const Value_kind& found) { return found.read(held, value_id, found.label, receiver); });
            });
        },
        values::receiver_of(values));
}

extern "C" rhino_status rhino_history_values_write(CRhinoHistory* history, rhino_history_value_kind kind, int32_t value_id, const void* _Nullable values, size_t count, int32_t* refused) noexcept {
    return values::boundary(
        [=](CRhinoHistory& target, std::int32_t& named) {
            return values::bounded_count<int>(count).and_then([kind](int) { return value_kinds.decode(kind); }).and_then([&](const Value_kind& found) {
                return found.write(target, value_id, values, count, named);
            });
        },
        borrowed(history),
        values::cleared(refused, -1));
}

extern "C" rhino_status rhino_history_links_read(uint32_t document, rhino_rows links) noexcept {
    return values::boundary(links, [document] { return values::document_of(document).transform(links_in); });
}

extern "C" rhino_status rhino_history_relation_read(rhino_object object, rhino_uuid other, rhino_history_relation* relation) noexcept {
    return values::boundary(borrowed(relation), [object, id = std::bit_cast<ON_UUID>(other)] {
        return values::object_of(object).and_then([&id](const CRhinoObject& found) {
            return present(found.Document(), values::Rhino_error::missing).transform([&](const CRhinoDoc& doc) {
                const auto history = borrowed(found.HistoryRecord());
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

extern "C" rhino_status rhino_history_record_read(uint32_t document, rhino_uuid record, rhino_history_record* facts, rhino_rows antecedents, rhino_rows descendants) noexcept {
    return values::boundary(borrowed(facts), [&, document, id = std::bit_cast<ON_UUID>(record)] {
        return values::document_of(document).and_then(std::bind_front(record_of, id)).and_then([&](const CRhinoHistoryRecord& found) {
            const rhino_history_record held{.command = std::bit_cast<rhino_uuid>(found.m_hr.m_command_id), .version = found.HistoryVersion(), .reserved = 0U};
            ON_SimpleArray<ON_UUID> antecedent_ids;
            ON_SimpleArray<ON_UUID> descendant_ids;
            return require(found.GetAntecedents(antecedent_ids) >= 0 && found.GetDescendants(descendant_ids) >= 0, values::Rhino_error::failed)
                .and_then([&] { return values::answer(antecedents, antecedent_ids); })
                .and_then([&] { return values::answer(descendants, descendant_ids); })
                .transform([held] { return held; });
        });
    });
}

extern "C" rhino_status rhino_history_record_purge(uint32_t document, rhino_uuid record) noexcept {
    return values::boundary([document, id = std::bit_cast<ON_UUID>(record)] {
        return values::open_document(document).and_then([&id](CRhinoDoc& found) { return require(found.m_history_record_table.PurgeHistoryRecord(id) > 0, values::Rhino_error::missing); });
    });
}

// --- [REPLAY]

namespace {

auto replace_result(CRhinoObjectPair& result, const ON_Geometry& geometry, std::optional<const ON_3dmObjectAttributes&> attributes) -> std::expected<void, values::Rhino_error> {
    return object_from(geometry, borrowed(result.m_object[0]), attributes).transform([&result](std::unique_ptr<CRhinoObject> made) {
        const std::unique_ptr<CRhinoObject> replaced{std::exchange(result.m_object[1], made.release())};
    });
}

}

extern "C" rhino_status rhino_history_broken_count_read(bool reset, int32_t* count) noexcept {
    return values::boundary(borrowed(count), values::main_thread_only([reset] {
        return present(RhinoHistoryManager(), values::Rhino_error::missing).transform([reset](CRhinoHistoryManager& manager) {
            const auto broken = manager.BrokenRecordCount();
            auto* const cleared = reset ? &manager : nullptr;
            std::ranges::for_each(borrowed(cleared), &CRhinoHistoryManager::ZeroBrokenRecordCounter);
            return broken;
        });
    }));
}

extern "C" rhino_status rhino_history_broken_report(uint32_t document, rhino_uuid command, bool drag) noexcept {
    return values::boundary([document, drag, id = std::bit_cast<ON_UUID>(command)] {
        return values::document_of(document).and_then([&](CRhinoDoc& found) {
            return build_from(
                [&](CRhinoHistoryManager& history, const std::optional<std::reference_wrapper<CRhinoCommand>>& issued) {
                    history.CheckForBrokenRecords(static_cast<int>(drag), found.RuntimeSerialNumber(), issued ? &issued->get() : nullptr);
                },
                present(RhinoHistoryManager(&found), values::Rhino_error::missing),
                decode_optional(ON_UuidIsNil(id) ? std::nullopt : std::optional<const ON_UUID&>{id},
                    [](const ON_UUID& held) static { return present(RhinoApp().RhinoCommandManager().LookupCommand(held), values::Rhino_error::missing); }));
        });
    });
}

extern "C" rhino_status rhino_history_replay(uint32_t document) noexcept {
    return values::boundary([document] {
        return values::open_document(document).and_then([](CRhinoDoc& found) static {
            return present(RhinoHistoryManager(&found), values::Rhino_error::missing).and_then([&](CRhinoHistoryManager& manager) {
                const auto result = manager.UpdateDescendants(found);
                return require(result == CRhinoCommand::success || result == CRhinoCommand::nothing, values::Rhino_error::declined);
            });
        });
    });
}

extern "C" rhino_status rhino_history_result_update(void* results, int32_t index, const ON_Geometry* geometry, const ON_3dmObjectAttributes* _Nullable attributes) noexcept {
    return values::boundary(values::main_thread_only([index, stated = borrowed(attributes)](ON_SimpleArray<CRhinoObjectPair>& pairs, const ON_Geometry& held) {
        return present(pairs.At(index), values::Rhino_error::out_of_range).and_then([&](CRhinoObjectPair& pair) { return replace_result(pair, held, stated); });
    }),
        borrowed(static_cast<ON_SimpleArray<CRhinoObjectPair>*>(results)),
        borrowed(geometry));
}

}
