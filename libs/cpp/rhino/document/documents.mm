#include "documents.h"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

auto is_editable(const CRhinoObject& object) -> bool { return !object.IsReference() && object.IsNormal(); }

auto is_grip_replaceable(const CRhinoObject& object) -> bool { return object.GripsOn() == 0 || object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(); }

auto replacement_control(const ON_MorphControl& shape, std::optional<const ON_MorphControl&> previous) -> ON_MorphControl {
    ON_MorphControl replacement{shape};
    replacement.m_captive_id = previous ? previous->m_captive_id : ON_UuidList{};
    return replacement;
}

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(borrowed(documents), [] static {
        return values::require_main_thread().transform(
            [] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; });
    });
}

extern "C" rhino_status rhino_document_close(uint32_t document) noexcept {
    return values::boundary(
        [=] { return document_at(document).and_then([=](const CRhinoDoc& held) { return values::require(held.IsClosing() || CRhinoDoc::CloseDocument(document), values::Rhino_error::declined); }); });
}

// --- [PAGES]

namespace {

auto sort_groups(CRhinoDoc& doc, std::span<const std::int32_t> order) -> std::expected<void, values::Rhino_error> {
    auto& table = doc.PageViewGroupTable();
    auto ranks = std::views::indices(order.size())
                 | std::views::transform([order](std::size_t position) { return std::pair{order[position], position}; })
                 | std::ranges::to<ankerl::unordered_dense::map<std::int32_t, std::size_t>>();
    return values::require(ranks.size() == order.size(), values::Rhino_error::invalid)
        .and_then([&] { return each(order, [&table](std::int32_t index) { return values::require(table.PageViewGroupFromIndex(index, false) != nullptr, values::Rhino_error::missing); }); })
        .transform([&] {
            const auto compare = [](const CRhinoPageViewGroup* left, const CRhinoPageViewGroup* right, void* context) static -> int {
                const auto key_of = [&held = *static_cast<const ankerl::unordered_dense::map<std::int32_t, std::size_t>*>(context)](const CRhinoPageViewGroup* group) {
                    const int index = group != nullptr ? group->Index() : -1;
                    const auto found = held.find(index);
                    return std::tuple{
                        found != held.end() ? found->second : held.size(),
                        group != nullptr && group->m_sort_index >= 0 ? std::int64_t{group->m_sort_index} : std::numeric_limits<std::int64_t>::max(),
                        index
                    };
                };
                const auto ordering = key_of(left) <=> key_of(right);
                return static_cast<int>(std::is_gt(ordering)) - static_cast<int>(std::is_lt(ordering));
            };
            table.Sort(compare, [](const CRhinoPageViewGroup* group, void*) static -> int { return group == nullptr || group->IsDeleted() ? 1 : 0; }, &ranks);
        });
}

}

extern "C" rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count) noexcept {
    return values::boundary([document, indices, count] { return values::build_from(sort_groups, document_at(document), values::elements_of(indices, count)); });
}

// --- [UNDO]

namespace {

auto undo_records_of(const CRhinoDoc& doc, int before) -> rhino_undo_records {
    const auto count = doc.UndoRecordCount();
    return {.bytes = doc.UndoRecordMemorySize(), .count = static_cast<std::uint32_t>(std::max(0, count)), .culled = static_cast<std::uint32_t>(std::max(0, before - count))};
}

}

extern "C" rhino_status rhino_undo_records_read(uint32_t document, rhino_undo_records* records) noexcept {
    return values::boundary(borrowed(records), [document] { return document_at(document).transform([](const CRhinoDoc& found) static { return undo_records_of(found, found.UndoRecordCount()); }); });
}

extern "C" rhino_status rhino_undo_records_cull(uint32_t document, uint32_t kept, size_t budget, rhino_undo_records* records) noexcept {
    return values::boundary(borrowed(records), [document, kept, budget] {
        return values::build_from(
            [budget](int floor, CRhinoDoc& found) {
                const auto before = found.UndoRecordCount();
                found.CullUndoRecords(floor, budget);
                return undo_records_of(found, before);
            },
            values::bounded_count<int>(kept),
            document_at(document));
    });
}

}
