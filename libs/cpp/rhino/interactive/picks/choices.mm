#include "rhino/interactive/picks/choices.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::picks {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence answers{
    values::Row{.encoded = rasm_rhino_choice_kind_one, .decoded = 1},
    values::Row{.encoded = rasm_rhino_choice_kind_only, .decoded = 3},
    values::Row{.encoded = rasm_rhino_choice_kind_all, .decoded = 4},
    values::Row{.encoded = rasm_rhino_choice_kind_other_selection, .decoded = 5}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto candidate_of(const rasm_rhino_object_component& stated) -> std::expected<CRhinoObjRef, values::Rhino_error> {
    return values::reference_of(stated).and_then(
        [](std::optional<CRhinoObjRef> named) { return values::require(named.has_value(), values::Rhino_error::invalid).transform([&named] { return *std::move(named); }); });
}

auto choose(const rasm_rhino_choice_request& request) -> std::expected<rasm_rhino_choice, values::Rhino_error> {
    const auto ask = [&request](CRhinoView& view, const std::vector<CRhinoObjRef>& candidates) -> std::expected<rasm_rhino_choice, values::Rhino_error> {
        const int preferred = request.preferred >= 0 && std::cmp_less(request.preferred, candidates.size()) ? request.preferred : -1;
        int selected{-1};
        const int answer =
            RhinoChooseOneObject(&view, POINT{.x = request.at.x, .y = request.at.y}, static_cast<int>(candidates.size()), candidates.data(), &selected, preferred, nullptr, request.offers_all);
        return answers.encode(answer)
            .transform([selected](rasm_rhino_choice_kind kind) {
                return std::expected<rasm_rhino_choice, values::Rhino_error>{rasm_rhino_choice{.kind = kind, .index = kind == rasm_rhino_choice_kind_all ? -1 : selected}};
            })
            .value_or(std::unexpected{values::Rhino_error::declined});
    };
    return values::require(values::on_main_thread(), values::Rhino_error::declined)
        .and_then([&request] { return values::elements_of(request.candidates, request.count); })
        .and_then([](std::span<const rasm_rhino_object_component> candidates) {
            return values::require(!candidates.empty() && std::in_range<int>(candidates.size()), values::Rhino_error::invalid).and_then([candidates] {
                return values::traverse(candidates, candidate_of);
            });
        })
        .and_then([&](const std::vector<CRhinoObjRef>& candidates) { return values::view_of(request.view).and_then([&](CRhinoView& view) { return ask(view, candidates); }); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_object_choose(const rasm_rhino_choice_request* request, rasm_rhino_choice* choice) noexcept {
    return values::boundary(values::borrowed(choice), choose, values::borrowed(request));
}

}
