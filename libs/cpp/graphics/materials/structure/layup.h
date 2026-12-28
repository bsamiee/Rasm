#pragma once

#include "constituents.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_ply_body : uint32_t {
    material_ply_body_sheet MEANING("Veneer or cloth, its grain or warp along the turn of the ply"),
    material_ply_body_mat MEANING("Flakes, strands or chopped tow pressed flat over one another"),
    material_ply_body_core MEANING("Honeycomb or another light body between the skins")
} material_ply_body;

typedef struct material_ply {
    material_ply_body body MEANING("What it is made of");
    uint32_t count PARAMETER(parameter_unit_one, 0, 1024, "Plies alike laid one under another, a single one below 2") USUAL(1, 24) SUBJECT(pattern);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of one of them once pressed or cured, a flake's or a tow's in a mat") USUAL(0.0001F, 0.02F) SUBJECT(form);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the first of them in the panel") SUBJECT(pattern);
    float crossing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each one against the one over it, a quarter turn in plywood") SUBJECT(pattern);
    float coarsening PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Doublings of the length and width of its flakes over those the panel states, finer below 0") USUAL(-1.0F, 1.0F) SUBJECT(form);
    packed_float2 piece PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of the strips, lamellae or sheets that lie side by side in it, 0 along an axis it runs on without a joint")
        USUAL(0.0F, 3.0F) SUBJECT(pattern);
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the gap left between two of those") USUAL(0.0F, 0.005F) SUBJECT(joints);
    uint32_t substance ENTRY("substances", "Substance of the panel's list it is made of, the first where none is named");
#ifdef __METAL_VERSION__
    auto plies() const -> uint { return metal::max(count, 1U); }

    auto depth() const -> float { return float(plies()) * thickness; }
#endif
} material_ply;

ROWS(material_ply);

typedef enum __attribute__((enum_extensibility(closed))) material_layup_symmetry : uint32_t {
    material_layup_symmetry_none MEANING("Laid once through"),
    material_layup_symmetry_even MEANING("Turned back at its middle, so its last ply lies there twice"),
    material_layup_symmetry_odd MEANING("Turned back within its last ply, as skins about one core or veneers about the middle one")
} material_layup_symmetry;

typedef struct material_layup {
    material_ply_rows plies MEANING("Plies from the face inward, each row a run of equal ones");
    uint32_t repeats PARAMETER(parameter_unit_one, 0, 1024, "Times the order is laid before it turns back, once below 2") USUAL(1, 12) SUBJECT(pattern);
    material_layup_symmetry symmetry MEANING("Whether the other half mirrors this one, as in a panel that stays flat");
    material_roughness waves MEANING("Rise and fall of the plies inside, fading out at both faces, each rise 30 times as long as it is high or more");
    material_constituent adhesive MEANING("Glue or resin between the plies, as a cut shows it");
    float bond PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of it between two plies") USUAL(0.0F, 0.0002F) SUBJECT(joints);
    material_patches dry MEANING("Places in a bond the adhesive never reached");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth such a place, or a gap between two pieces, runs in from a cut edge") USUAL(0.0F, 0.002F) SUBJECT(joints);
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height a bond stands over the plies it joins on a cut face, negative where it sits back") USUAL(-0.0001F, 0.0001F) SUBJECT(relief);
    uint32_t seed SEED("Draw of the layup");
#ifdef __METAL_VERSION__
    auto whole() const -> struct Ply_stack;
    auto holds(const material_ply_body body) const -> bool;
    auto laid(const uint index, const struct Ply_stack stack) const -> struct Laid_ply;
    auto missed(const Surface_location at, const uint element, const uint line, const Dual<2> parting = 0.0F) const -> Dual<2>;

    template <typename Form>
    auto cut(const Surface_state held, const uint joint, const Form form) const -> Surface_state;

    template <typename Form>
    auto cut(const Surface_state held, const uint joint, const Form form, const Dual<2> depth, const Dual<2> parting = 0.0F) const -> Surface_state;

private:
    template <typename Beyond>
    auto run(const Beyond beyond) const -> struct Ply_run;

    auto met(const float below, const struct Ply_stack stack) const -> uint;
#endif
} material_layup;

static_assert(sizeof(material_ply) == 40U && alignof(material_layup) == 8U);

#ifdef __METAL_VERSION__

struct Ply_run {
    material_ply ply;
    uint first;
    float top;
};

struct Ply_stack {
    uint order;
    float period;
    uint laps;
    uint count;
    float depth;
};

struct Ply_piece {
    float2 middle;
    Dual<2> inside;
    uint key;
};

struct Laid_ply {
    material_ply ply;
    uint index;
    float top;
    float turn;

    auto seat(const Surface_location at, const float turned = 0.0F, const float above = 0.0F) const -> Surface_location {
        const auto axis = rotation(turned - turn);
        const auto into = [&](const float3 way) { return float3(axis * way.xy, way.z); };
        return {into(at.point) + float3(0.0F, 0.0F, top - above), into(at.dx), into(at.dy)};
    }

    auto piece(const Surface_location seat, const uint key) const -> Ply_piece;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Beyond>
inline auto material_layup::run(const Beyond beyond) const -> Ply_run {
    const auto next = [&](const uint index, const Ply_run held) { return Ply_run{plies.first[index + 1U], held.first + held.ply.plies(), held.top + held.ply.depth()}; };
    const material_ply face = plies.count > 0U ? material_ply(plies.first[0]) : material_ply{};
    return fold(Steps<field_rows_limit>(metal::subsat(plies.count, 1U)), Ply_run{face, 0U, 0.0F}, next, beyond);
}

inline auto material_layup::whole() const -> Ply_stack {
    const Ply_run last = run([](const Ply_run) { return true; });
    const uint order = last.first + last.ply.plies();
    const float period = last.top + last.ply.depth();
    const uint laps = metal::max(repeats, 1U);
    const uint sides = symmetry == material_layup_symmetry_none ? 1U : 2U;
    const uint shared = uint(symmetry == material_layup_symmetry_odd);
    return {order, period, laps, sides * order * laps - shared, float(sides * laps) * period - float(shared) * last.ply.thickness};
}

inline auto material_layup::holds(const material_ply_body body) const -> bool {
    return fold(Steps<field_rows_limit>(plies.count), false, [&](const uint index, const bool held) { return held || plies.first[index].body == body; });
}

inline auto material_layup::laid(const uint index, const Ply_stack stack) const -> Laid_ply {
    const bool turned = index >= stack.order * stack.laps;
    const uint place = turned ? stack.count - 1U - index : index;
    const uint within = place % stack.order;
    const Ply_run held = run([&](const Ply_run at) { return within >= at.first + at.ply.plies(); });
    const float steps = float(within - held.first);
    const float above = float(place / stack.order) * stack.period + held.top + steps * held.ply.thickness;
    return {held.ply, index, turned ? stack.depth - above - held.ply.thickness : above, held.ply.turn + steps * held.ply.crossing};
}

inline auto material_layup::met(const float below, const Ply_stack stack) const -> uint {
    const bool turned = below > float(stack.laps) * stack.period;
    const float within = turned ? stack.depth - below : below;
    const float lap = metal::clamp(metal::floor(safe_div(within, stack.period)), 0.0F, float(stack.laps - 1U));
    const float rest = within - lap * stack.period;
    const Ply_run held = run([&](const Ply_run at) { return rest >= at.top + at.ply.depth(); });
    const float steps = metal::clamp(metal::floor(safe_div(rest - held.top, held.ply.thickness)), 0.0F, float(held.ply.plies() - 1U));
    const uint place = uint(lap) * stack.order + held.first + uint(steps);
    return turned ? stack.count - 1U - place : place;
}

inline auto material_layup::missed(const Surface_location at, const uint element, const uint line, const Dual<2> parting) const -> Dual<2> {
    return with<&material_patches::seed>(dry, branch(element ^ seed ^ dry.seed, line))(at * float3(1.0F, 1.0F, 0.0F), parting);
}

inline auto Laid_ply::piece(const Surface_location seat, const uint key) const -> Ply_piece {
    const float2 size(ply.piece);
    const bool2 divided = size > 0.0F;
    const float row = divided.y ? metal::floor(seat.point.y / size.y) : 0.0F;
    const float stagger = divided.x ? unit_draws(key, as_type<uint>(int(row))).x : 0.0F;
    const float column = divided.x ? metal::floor(seat.point.x / size.x + stagger) : 0.0F;
    const float2 middle = metal::select(float2(0.0F), (float2(column - stagger, row) + 0.5F) * size, divided);
    const auto edge = [&](const int axis) {
        const Dual<2> place(seat.point[axis] - middle[axis], float2(seat.dx[axis], seat.dy[axis]));
        return divided[axis] ? 0.5F * (size[axis] - ply.opening) - abs(place) : Dual<2>(INFINITY);
    };
    return {middle, min(edge(0), edge(1)), metal::any(divided) ? pcg(uint3(key, as_type<uint2>(int2(float2(column, row))))).x : key};
}

template <typename Form>
[[gnu::always_inline]] inline auto material_layup::cut(const Surface_state held, const uint joint, const Form form) const -> Surface_state {
    return cut(held, joint, form, Dual<2>(-held.stock.point.z, float2(-held.stock.dx.z, -held.stock.dy.z)));
}

template <typename Form>
[[gnu::always_inline]] inline auto material_layup::cut(const Surface_state held, const uint joint, const Form form, const Dual<2> depth, const Dual<2> parting) const -> Surface_state {
    constexpr float easing = 8.0F;
    const Surface_location at = held.stock;
    const Ply_stack stack = whole();
    const uint pressed = held.element ^ seed;
    const Dual<2> below = depth.without_unresolved_variance();
    const auto wandered = [&] {
        const Dual<2> room = saturate(min(below, stack.depth - below) / (easing * waves.amplitude));
        return below + waves(at, branch(pressed, ~0U)).without_unresolved_variance() * room;
    };
    const Dual<2> level = waves.active() ? wandered() : below;
    const Surface_location flat{float3(at.point.xy, -level.value), float3(at.dx.xy, -level.slope.x), float3(at.dy.xy, -level.slope.y)};

    const Laid_ply own = laid(met(level.value, stack), stack);
    const Dual<2> upper = own.index > 0U ? level - own.top : Dual<2>(INFINITY);
    const Dual<2> lower = own.index + 1U < stack.count ? own.top + own.ply.thickness - level : Dual<2>(INFINITY);
    const bool raised = upper.value < lower.value;
    const Dual<2> contact = raised ? upper : lower;
    const uint beside = raised ? own.index - 1U : own.index + 1U;

    const float seen = stack.count > 1U ? frequency_clamp(safe_div(metal::length(level.slope), own.ply.thickness)) : 1.0F;
    const Dual<2> beyond = shape_coverage(contact + 0.5F * bond);
    const Dual<2> filled = shape_coverage(contact - 0.5F * bond) - beyond;
    const Dual<2> glued = filled * seen + metal::min(safe_div(bond, own.ply.thickness), 1.0F) * (1.0F - seen);
    const Dual<2> other = beyond / max(1.0F - filled, FLT_EPSILON) * seen + 0.5F * (1.0F - seen);

    const auto unfilled = [&](const uint line, const Dual<2> open) {
        const float hidden = open.value * safe_div(gap * gap, gap * gap + bond * bond);
        return held
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element, &Surface_state::pores, &Surface_state::hardness, &Surface_state::local_visibility>(
                adhesive.stated() ? adhesive.surface() : held.surface, joint, branch(pressed, 2U * line + 1U), open, adhesive.resistance(held.hardness), held.local_visibility * (1.0F - hidden))
            .raised(relief - open * gap);
    };
    const auto joined = [&](const uint step, const Surface_state section) __attribute__((always_inline)) {
        const Laid_ply ply = step > 0U ? laid(beside, stack) : own;
        const Surface_location seat = ply.seat(flat);
        const Ply_piece piece = ply.piece(seat, branch(pressed, 2U * ply.index));
        const Surface_location within = {seat.point - float3(piece.middle, 0.0F), seat.dx, seat.dy};
        const auto unit = with<&Surface_unit::within>(held.unit, within * float3(1.0F, -1.0F, 1.0F));
        const Dual<2> open = shape_coverage(piece.inside) - shape_coverage(piece.inside + ply.ply.opening);
        const Surface_state solid = form(ply, held.with<&Surface_state::stock, &Surface_state::element, &Surface_state::unit>(seat, piece.key, unit));
        const Surface_state made = open.value > 0.0F ? covered(solid, unfilled(ply.index, 1.0F), open) : solid;
        return step > 0U ? covered(section, made, other) : made;
    };
    const Surface_state section = fold(Steps<2U>(other.value > 0.0F ? 2U : 1U), held, joined);
    const auto bonded = [&] {
        const uint line = metal::min(own.index, beside);
        return covered(section, unfilled(line, missed(at, held.element, line, parting)), glued);
    };
    return (glued.value > 0.0F ? bonded() : section).with<&Surface_state::unit>(held.unit);
}

#endif
