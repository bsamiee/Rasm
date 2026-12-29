#include <metal_stdlib>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "stripes.h"
#include "stripes.hxx"
#include "structure_tensor.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint stripes_stage [[function_constant(stripes_constant_stage)]];

namespace {

constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Stripe_solution {
    metal::texture2d<float, metal::access::read> waves;
    metal::texture2d<float, metal::access::read> held;
    metal::texture2d<float, metal::access::read> carried;
    Stripe_pass record;

    struct Walk {
        Stripe_wave wave;
        float2 rise;
        int2 cell;
        float sense;
        bool open;
    };

    auto wave(const int2 cell) const -> Stripe_wave { return Stripe_wave::of(clamped(waves, cell), record.rows.stagger, record.axes.aspect(float2(cell) + 0.5F)); }

    auto grid() const -> Halved_grid { return {texture_extent(waves), record.level}; }

    // --- [SOLVING]

    auto walked(const float2 start, const float2 end, const uint level) const -> Walk {
        const Steps<8U> steps(1U << metal::min(level, 3U));
        const float2 stride = (end - start) / float(steps.count);
        const int2 first = int2(metal::floor(start));
        const auto advanced = [&](const uint index, const Walk prior) {
            const int2 cell = int2(metal::floor(start + float(index + 1U) * stride));
            const Stripe_wave next = wave(cell);
            const float sense = prior.wave.facing(next);
            const Stripe_wave turned = next.turned(sense);
            return Walk{turned, prior.rise + 0.5F * (prior.wave.rise(stride) + turned.rise(stride)), cell, sense, !prior.wave.parted(next, cell - prior.cell)};
        };
        return fold(steps, Walk{wave(first), float2(0.0F), first, 1.0F, true}, advanced, [](const Walk prior) { return prior.open; });
    }

    auto joined(const Phase_mean mean, const float2 at, const Halved_grid cells, const int2 cell, const float share) const -> Phase_mean {
        const auto expected = [&] {
            const Walk walk = walked(at, cells.center(cell), cells.level);
            const float4 other = held.read(uint2(cell));
            return mean.joined(walk.sense * other.xy - walk.rise, walk.sense * other.z, walk.open ? share * walk.wave.trust : 0.0F);
        };
        return share > 0.0F && cells.holds(cell) ? expected() : mean;
    }

    auto remembered(const Phase_mean mean, const float2 at) const -> Phase_mean {
        constexpr float steadiness = 8.0F;
        const auto past = [&] {
            const float4 kept = clamped(carried, int2(metal::floor(at)));
            return mean.joined(kept.xy, kept.z, steadiness * kept.w);
        };
        return metal::is_null_texture(carried) ? mean : past();
    }

    auto descended(const int2 cell) const -> float4 {
        const float2 at = grid().center(cell);
        const Phase_mean start = remembered(Phase_mean{}, at);
        const auto above = [&] { return fold_above(cell, start, [&](const int2 parent, const float share, const Phase_mean mean) { return joined(mean, at, grid().above(), parent, share); }); };
        const Phase_mean mean = metal::is_null_texture(held) ? start : above();
        return float4(mean.phases(), mean.sense(), 0.0F);
    }

    auto rounded(const int2 cell) const -> float4 {
        const float2 at = grid().center(cell);
        const float4 own = held.read(uint2(cell));
        const Phase_mean start = remembered(Phase_mean{}.joined(own.xy, own.z, 0.5F), at);
        const Phase_mean mean = fold(Steps<9U>(), start, [&](const uint index, const Phase_mean gathered) {
            const int2 step = int2(uint2(index % 3U, index / 3U)) - 1;
            const int apart = metal::abs(step.x) + metal::abs(step.y);
            return joined(gathered, at, grid(), cell + step, apart == 0 ? 0.0F : 1.0F / float(apart));
        });
        return float4(mean.phases(), mean.sense(), 0.0F);
    }

    // --- [FINISHING]

    auto begun(const int2 cell) const -> float {
        struct Corner {
            Stripe_wave wave;
            float2 phases;
            int2 cell;
        };

        struct Turn {
            float rows = 0.0F;
            float sense = 1.0F;
            bool sharp = false;
            bool parted = false;
        };

        const auto corners = collected<4U>([&](const uint index) {
            const int2 at = metal::min(cell + int2(uint2((index + 1U) >> 1U, index >> 1U) & 1U), int2(texture_extent(waves)) - 1);
            return Corner{wave(at), held.read(uint2(at)).xy, at};
        });
        const Turn turn = fold(Steps<4U>(), Turn{}, [&](const uint index, const Turn total) {
            const Corner from = corners[index];
            const Corner to = corners[(index + 1U) & 3U];
            const int2 step = to.cell - from.cell;
            const float sense = from.wave.facing(to.wave);
            const float2 rise = 0.5F * (from.wave.rise(float2(step)) + to.wave.turned(sense).rise(float2(step)));
            const float2 risen = stripe_beside(from.phases, to.phases, sense, rise) - from.phases;
            const float aligned = metal::dot(from.wave.across, to.wave.across);
            const bool sharp = aligned * aligned < 0.25F * metal::length_squared(from.wave.across) * metal::length_squared(to.wave.across);
            return Turn{total.rows + total.sense * risen.x, total.sense * sense, total.sharp || sharp, total.parted || from.wave.parted(to.wave, step)};
        });
        return turn.parted ? 2.0F : turn.sharp || turn.sense < 0.0F ? 0.5F : held.read(uint2(cell)).z * metal::rint(turn.rows);
    }

    auto averaged(const int2 cell, const int2 axis) const -> float {
        constexpr uint most = 6U;

        struct Reached {
            Stripe_wave wave;
            int2 cell;
            float phase;
            float2 sum;
            bool open;
        };

        struct Way {
            Stripe_wave wave;
            bool open;
        };

        const bool ending = axis.y != 0;
        const Stripe_wave own = wave(cell);
        const float deviation = 0.6F / metal::max(metal::length(own.across), FLT_MIN);
        const float across = M_PI_F * deviation * own.across.x;
        const float damping = ending ? metal::exp(-2.0F * across * across) : 1.0F;
        const float reach = metal::ceil(2.5F * deviation);
        const float gap = metal::max(metal::ceil(reach / float(most)), 1.0F);
        const auto value = [&](const float4 found) { return ending ? found.w : metal::cospi(2.0F * found.x); };
        const auto side = [&](const int toward) {
            const Reached start{own, cell, held.read(uint2(cell)).x, float2(0.0F), true};
            return fold(Steps<most>(metal::ceil(reach / gap)), start, [&](const uint index, const Reached last) {
                const float distance = gap * float(index + 1U);
                const int2 at = cell + toward * int(distance) * axis;
                const bool inside = last.open && metal::all(at >= 0 && at < int2(texture_extent(waves)));
                const auto beside = [&](const uint step, const Way passed) {
                    const Stripe_wave next = wave(last.cell + toward * int(step + 1U) * axis);
                    return Way{next, !passed.wave.parted(next, toward * axis)};
                };
                const Way way = fold(Steps<uint(imaging_stripes_most_texels)>(inside ? gap : 0.0F), Way{last.wave, inside}, beside, [](const Way passed) { return passed.open; });
                const float4 found = way.open ? held.read(uint2(at)) : float4(last.phase + last.wave.rise(float2(at - last.cell)).x);
                const float shown = way.open ? value(found) : damping * metal::cospi(2.0F * found.x);
                const float2 sum = last.sum + gaussian_weight(distance * distance, deviation) * float2(shown, 1.0F);
                return way.open ? Reached{way.wave, at, found.x, sum, true} : Reached{last.wave, last.cell, last.phase, sum, false};
            }).sum;
        };
        const float2 sum = float2(value(held.read(uint2(cell))), 1.0F) + side(1) + side(-1);
        return sum.x / sum.y * (ending ? 1.0F - metal::smoothstep(0.35F, 0.5F, metal::length(own.across)) : 1.0F);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [OUTLINES]

[[kernel]] void imaging_stripe_outlines(metal::texture2d<float, metal::access::write> outlines [[texture(0)]],
    metal::texture2d<float, metal::access::read> drawn [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    const constant imaging_stripes& record [[buffer(0)]]) {
    constexpr float step_of_slope = 0.934F;
    constexpr float reach = 0.75F;
    const uint2 position = grid_position();
    const auto found = [&] {
        const float2 rate = float2(texture_extent(picture)) / float2(texture_extent(outlines));
        const auto changed = [&](const float2 place) {
            const Texture_slopes held = texture_slopes(picture, rate * place, shading_texture_wrap_clamp, shading_texture_wrap_clamp);
            const float3 lightening = metal::powr(metal::max(held.value.rgb, 0x1p-10F), -2.0F / 3.0F) / 3.0F;
            return metal::float2x3(lightening * held.slope[0].rgb, lightening * held.slope[1].rgb);
        };
        const float2 place = graphics::shading::sample_position(position);
        const metal::float2x3 own = changed(place);
        const float2 along = Orientation::of(structure_tensor(own[0], own[1])).along;
        const float2 turned(-along.y, along.x);
        const float2 across = metal::copysign(1.0F, metal::dot(own * turned, float3(1.0F))) * turned;
        const float apart = metal::max(0.5F / rate.x, 1.0F);
        const auto climb = [&](const metal::float2x3 change) { return metal::length(change * across); };
        const float3 climbs(climb(changed(place - apart * across)), climb(own), climb(changed(place + apart * across)));
        const float bend = climbs.x - 2.0F * climbs.y + climbs.z;
        const float peak = bend < 0.0F ? 0.5F * apart * (climbs.x - climbs.z) / bend : INFINITY;
        return step_of_slope * climbs.y >= record.course.contrast && metal::abs(peak) <= reach ? float4(1.0F, 1.0F, (2.0F + peak) * across) : float4(0.0F);
    };
    outlines.write(metal::is_null_texture(drawn) ? found() : float4(drawn.read(position).xy, 0.0F, 0.0F), position);
}

[[kernel]] void imaging_stripe_contours(metal::texture2d<float, metal::access::write> contours [[texture(0)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(1)]],
    const device packed_ushort2* storage [[buffer(0)]],
    constant imaging_distance_transform& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Nearest_sites nearest{storage, texture_extent(outlines), settings};
    const float2 place = graphics::shading::sample_position(position);
    const int2 near = nearest(position, 0U);
    const int2 far = nearest(position, 1U);
    const float2 period = float2(bool2(settings.across == shading_texture_wrap_periodic, settings.down == shading_texture_wrap_periodic)) * float2(texture_extent(outlines));
    const auto middle = [&](const int2 site) {
        const float2 at = float2(site) + 0.5F;
        return at - period * metal::rint(safe_div(at - place, period));
    };
    const bool beyond = near.x < 0 || (far.x >= 0 && metal::distance_squared(place, middle(far)) > metal::distance_squared(place, middle(near)));
    const int2 site = beyond ? far : near;
    const auto lined = [&] {
        const float2 found = outlines.read(uint2(site)).zw;
        const float2 way = safe_normalize(place - middle(site));
        const auto sided = [&] {
            const bool apart = metal::any(near != far);
            return float4(middle(site) + (apart ? 0.5F : 0.0F) * way, metal::any(way != 0.0F) ? (apart && !beyond ? -way : way) : float2(1.0F, 0.0F));
        };
        const auto peaked = [&] { return float4(middle(site) + (metal::length(found) - 2.0F) * metal::normalize(found), metal::normalize(found)); };
        return metal::any(found != 0.0F) ? peaked() : sided();
    };
    contours.write(site.x >= 0 ? lined() : float4(0.0F), position);
}

[[kernel]] void imaging_stripe_borders(
    metal::texture2d<float, metal::access::write> directions [[texture(0)]], metal::texture2d<float, metal::access::read> lines [[texture(1)]], const constant imaging_stripes& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Contours::Line line = Contours::over(lines, float2(texture_extent(directions))).nearest(graphics::shading::sample_position(position));
    const float beside = metal::saturate(1.0F + record.course.bordering - line.distance() / record.spacing);
    directions.write(float4(metal::mix(float3(0.5F, 0.0F, 0.5F), structure_along(float2(line.across.y, -line.across.x)), beside), beside), position);
}

// --- [ROWS]

[[kernel]] void imaging_stripe_waves(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> directions [[texture(1)]],
    metal::texture2d<float> tone [[texture(2)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(3)]],
    const constant Stripe_pass& pass [[buffer(0)]]) {
    constexpr float least_trust = 0.0625F;
    const imaging_stripes record = pass.rows;
    const Rectilinear_axes axes = pass.axes;
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position);
    const float2 scale = axes.scale(at);
    const float2 uv = axes.place(at) / float2(axes.whole);
    const Outline_marks marks{outlines};
    const auto closed = [&](const float2 step) { return marks.between(uv, axes.place(at + step) / float2(axes.whole)); };
    const float4 found = metal::is_null_texture(directions) ? float4(0.0F) : directions.sample(picture_uv, uv);
    const float trust = record.course.following * Orientation::trust(metal::min(Orientation::of(found.xyz).coherence, found.w));
    const float2 form = Orientation::led(found.xyz, record.course.hand, record.course.following).along;
    const float2 facing = rotation(record.angle) * metal::copysign(1.0F, metal::dot(form, bearing(record.course.hand))) * form;
    const float darkness = metal::is_null_texture(tone) ? record.middle : metal::saturate(record.ground + metal::dot(float4(record.tone), tone.sample(picture_uv, uv)));
    const float2 closer = metal::clamp(metal::powr(float2(metal::max(darkness / record.middle, FLT_MIN)), float2(record.crowding)), float2(1.0F / record.reach), float2(record.reach)) / record.spacing;
    const bool4 links(closed(float2(1.0F, 0.0F)), closed(float2(-1.0F, 0.0F)), closed(float2(0.0F, 1.0F)), closed(float2(0.0F, -1.0F)));
    const float3 rates(scale * float2(-facing.y, facing.x) * closer.x, metal::sqrt(scale.x * scale.y) * closer.y / record.pitch);
    output.write(Stripe_wave::stored(rates, metal::max(trust, least_trust), links), position);
}

[[kernel]] void imaging_stripe_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> waves [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::read> last_stripes [[texture(3)]],
    metal::texture2d<float, metal::access::read> last_waves [[texture(4)]],
    const constant Stripe_pass& pass [[buffer(0)]]) {
    struct Kept {
        float2 from;
        float2 phases;
        float sense;
        float trust;
    };

    const imaging_stripes record = pass.rows;
    const Rectilinear_axes axes = pass.axes;
    const uint2 position = grid_position();
    const uint2 size = texture_extent(waves);
    const float2 extent = float2(size);
    const float2 at = graphics::shading::sample_position(position);
    const Stripe_wave own = Stripe_wave::of(waves.read(position), record.stagger, axes.aspect(at));
    const shading_motion_field field = record.course.motion;
    const auto reader = graphics::shading::Motion_reader::over(motion, field, float2(axes.whole));
    const float seconds = field.span < 0.0F ? field.span : -record.course.interval;
    const auto movement = [&](const float2 texels) {
        const float2 place = axes.place(texels);
        const graphics::shading::Motion moved = reader(place, seconds);
        return with<&graphics::shading::Motion::offset>(moved, axes.texel(place + moved.offset) - texels);
    };
    const auto kept = [&](const float2 place) {
        const graphics::shading::Motion moved = movement(place);
        const float2 from = place + moved.offset;
        const Ruled_place found = solved_rows(last_stripes, last_waves, from / extent, 1.0F / extent, record.stagger, {}, axes.aspect(from)).place;
        const float sense = metal::dot(found.across, own.across) < 0.0F ? -1.0F : 1.0F;
        return Kept{from, sense * found.cell.yx, sense, graphics::shading::inside_extent(from, size) ? moved.confidence : 0.0F};
    };
    const Kept here = kept(at);
    const auto strain = [&](const int2 step) {
        const auto measured = [&] {
            const float2 rise = own.rise(float2(step));
            return stripe_beside(here.phases, kept(at + float2(step)).phases, 1.0F, rise) - here.phases - rise;
        };
        return metal::any(own.closes(step)) || metal::any(int2(position) + step >= int2(size)) ? float2(0.0F) : measured();
    };
    const auto uncovered = [&] {
        constexpr uint points = 16U;
        constexpr float ring = 9.0F;
        const auto claimed = [&](const uint index, const bool) {
            const float2 beside = at + ring * fibonacci_point(index, points).disc();
            const float2 other = here.from - movement(beside).offset;
            const float missed = metal::distance(other + movement(other).offset, here.from);
            return graphics::shading::inside_extent(other, size) && metal::distance(other, at) > 1.0F && missed < 0.5F;
        };
        return !metal::is_null_texture(motion) && fold(Steps<points>(), false, claimed, [](const bool found) { return !found; });
    };
    const auto held = [&] {
        const float2 right = strain(int2(1, 0));
        const float2 down = strain(int2(0, 1));
        const float strayed = metal::max(metal::length(float2(right.x, down.x)) / metal::length(own.across), metal::length(float2(right.y, down.y)) / metal::length(own.along));
        return here.trust * (1.0F - metal::smoothstep(0.5F, 1.0F, strayed / metal::max(record.course.slack, FLT_MIN)));
    };
    output.write(float4(here.phases, here.sense, here.trust > 0.0F && !uncovered() ? held() : 0.0F), position);
}

[[host_name("imaging_stripes")]] [[kernel]] void stripes_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> waves [[texture(1)]],
    metal::texture2d<float, metal::access::read> held [[texture(2)]],
    metal::texture2d<float, metal::access::read> carried [[texture(3)]],
    const constant Stripe_pass& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 cell = int2(position);
    const Stripe_solution solution{waves, held, carried, record};
    const auto finished = [&] {
        const float4 own = held.read(position);
        return float4(own.z * own.xy, solution.begun(cell), solution.averaged(cell, int2(1, 0)));
    };
    const auto stated = [&] {
        switch (Stripes_stage(stripes_stage)) {
        case Stripes_stage::descent:
            return solution.descended(cell);
        case Stripes_stage::round:
            return solution.rounded(cell);
        case Stripes_stage::finish:
            return finished();
        case Stripes_stage::waves:
            return waves.read(position) * float4(float2(held.read(position).z), 1.0F, 1.0F);
        case Stripes_stage::mean:
            return float4(held.read(position).xyz, solution.averaged(cell, int2(0, 1)));
        }
    };
    output.write(stated(), position);
}
