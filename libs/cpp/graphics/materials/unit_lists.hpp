#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "bake.h"
#include "catalog.hpp"
#include "design.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "layouts/unit_list.h"
#include "layouts/unit_tally.hpp"
#include "unit_lists.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Layout_record {
    const Definition* stage;
    Record_bytes made;
    Address at;
    std::string kernels;
    std::vector<Address> objects;
    std::vector<Address> choices;
    std::vector<material_set_corner> edges;

    std::vector<const char* _Nullable> kinds;
    std::map<std::uint32_t, const char* _Nullable> lots;
};

struct Unit_search {
    material_unit_search window;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Set_units {
    packed_float2 repeat{};
    std::vector<material_set_unit> units{};
    std::vector<material_set_corner> corners{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout_record(const material_design& design, std::span<const material_node> given, std::uint32_t object, std::size_t node, const std::function<bool(std::string_view)>& published)
    -> std::expected<Layout_record, scheduling::Failure>;

auto faces(const Layout_record& record, const material_unit_request& request, const material_unit_measure& measure) -> std::vector<material_unit_region>;

auto landed(Layout_record record, material_landing along, material_landing up) -> Layout_record;

auto searches(std::span<const material_unit_region> faces, const material_unit_measure& measure, material_unit_state state) -> std::expected<std::vector<Unit_search>, scheduling::Failure>;

auto expected_units(std::span<const Unit_search> searches) -> material_unit_totals;

auto arranged(std::span<const material_set_unit> units, std::span<const material_set_corner> corners) -> Set_units;

auto cut_out(const Layout_record& record, const Set_units& whole, std::span<const material_unit_region> faces, const material_unit_measure& measure) -> Set_units;

auto start_of(const Set_units& found, const Unit_count& count, material_landing along, material_landing up) -> material_unit_start;

auto write(const Layout_record& record, const Set_units& found, Unit_count count, material_unit_list& list) -> void;

}

#pragma clang assume_nonnull end
