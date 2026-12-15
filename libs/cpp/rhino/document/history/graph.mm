#include "rhino/document/history/graph.h"

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            const std::int32_t broken{manager.BrokenRecordCount()};
            const auto settle = resets ? +[](CRhinoHistoryManager& counted) static { counted.ZeroBrokenRecordCounter(); } : +[](CRhinoHistoryManager&) static {};
            settle(manager);
            return broken;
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

}
