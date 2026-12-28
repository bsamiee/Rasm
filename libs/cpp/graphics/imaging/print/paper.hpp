#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet_light.h"

#ifndef __METAL_VERSION__
#include <cstdint>
#include <expected>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "paper.h"
#include "processes.h"

namespace graphics::imaging {

#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    rip_table_steps = 256U,
    rip_table_run = 16U,
    rip_table_runs = rip_table_steps / rip_table_run,
    rip_table_width MEANING("Points of the path, then the circle around each run of them, then the length of the whole, the side torn away and whether it starts inside the sheet") = rip_table_steps
        + rip_table_runs + 1U
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet_rows {
    uint32_t folds MEANING("Rows of Sheet_crease after the sheet that follows these counts in one buffer, in the order of folding");
    uint32_t curls MEANING("Rows of Paper_curl after them");
    uint32_t rips MEANING("Rows of Paper_rip after them");
    uint32_t points MEANING("Rows of Rip_point after them");
    uint32_t fasteners MEANING("Rows of Paper_fastener after them");
    uint32_t waves MEANING("Rows of Paper_waves after them");
    uint32_t marks MEANING("Rows of Paper_marks after them, in the order they came to the sheet");
};

struct Sheet_lighting {
    Sheet_light light;
    packed_float2 center MEANING("Place on the sheet in the middle of the view, meters");
    float texel_size;
    float highest MEANING("Height of the tallest flap or fold over the sheet around it, for which shadows are sought. 0 for none");
    packed_float2 around MEANING("Place in the middle of the coarser form around the view");
    float around_texel;
};

static_assert(sizeof(Sheet_lighting) == sizeof(Sheet_light) + 28U && alignof(Sheet_lighting) == 4U);

#ifndef __METAL_VERSION__

struct Sheet_view {
    packed_float2 center;
    float texel;
    std::uint32_t columns;
    std::uint32_t rows;

    auto plane(scheduling_format format) const -> scheduling_resource { return scheduling::plane(format, columns, rows); }
};

struct Print_job {
    Print_process process;
    std::vector<Print_plate> plates;
    Whole_sheet sheet;
    Sheet_light light;

    auto plated() const -> scheduling::Record;
    auto seen(const Sheet_view& view) const -> scheduling::Record;
    auto rows() const -> scheduling::Record;
    auto bends() const -> bool;
    auto carries() const -> float;
    auto moves() const -> float;
    auto around(const Sheet_view& view, float reach, float texel, bool turned = false) const -> Sheet_view;
};

struct Sheet_planes {
    scheduling::Resource bare;
    scheduling::Resource place;
    scheduling::Resource stain;
};

struct Printed_films {
    scheduling::Resource impressions;
    scheduling::Resource surroundings MEANING("The same films around the view on a coarser grid, for what a place reads beside itself");
    Sheet_view around;
    scheduling::Resource relief;
    scheduling::Resource inks;
    scheduling::Resource tooth;
    scheduling::Resource lamp;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto handled(const Print_job& job) -> std::expected<void, scheduling_refusal>;
auto rip_paths(scheduling::Plan& plan, const Print_job& job) -> scheduling::Resource;
auto formed(scheduling::Plan& plan, const Print_job& job, const Sheet_view& view, scheduling::Resource paths, bool finished) -> Sheet_planes;
auto light_sheet(scheduling::Plan& plan, const Print_job& job, const Sheet_view& view, scheduling::Resource paths, const Sheet_planes& form, const Printed_films& films) -> void;

}

#endif
