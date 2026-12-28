#include <metal_stdlib>

#include "graphics/effects/volumes/froxels.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "sprites.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constant uint sprite_order [[function_constant(effect_sprites_constant_order)]];
constant bool resumes [[function_constant(effect_sprites_constant_resumes)]];

constexpr constant uint tile_threads = effect_sprite_tile * effect_sprite_tile;
constexpr constant uint window_sprites = 512U;
constexpr constant uint windows_a_round = 4U;
constexpr constant uint waiting_layers = 4U;
constexpr constant uint edge_taps = 4U;
constexpr constant uint lens_taps = 8U;
constexpr constant uint small_side = 4U;
constexpr constant float pixel_reach = 0.5F;
constexpr constant float bell_filter = 0.45F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLACES]

struct Crossed_tiles {
    uint level;
    uint2 first;
    uint2 across;

    static auto of(const metal::float2x2 bounds, constant effect_sprite_grid& grid) -> Crossed_tiles {
        const float2 last_pixel = float2(uint2(grid.across, grid.down) - 1U);
        const uint2 first = uint2(metal::clamp(bounds[0], 0.0F, last_pixel)) / uint(effect_sprite_tile);
        const uint2 last = uint2(metal::clamp(bounds[1], 0.0F, last_pixel)) / uint(effect_sprite_tile);
        const auto span = [&](const uint halvings) { return (last >> halvings) - (first >> halvings) + 1U; };
        const auto crowded = [&](const uint halvings) { return span(halvings).x * span(halvings).y > grid.tiles; };
        const uint level = fold(Steps<effect_sprite_level_limit>(grid.levels - 1U), 0U, [](const uint, const uint held) { return held + 1U; }, crowded);
        return {level, first >> level, span(level)};
    }

    auto count() const -> uint { return across.x * across.y; }

    auto place(const uint index, constant effect_sprite_grid& grid) const -> uint {
        const uint2 tile = first + uint2(index % across.x, index / across.x);
        return tile_place(tile, level, grid);
    }

    static auto tile_place(const uint2 tile, const uint level, constant effect_sprite_grid& grid) -> uint {
        const uint side = uint(effect_sprite_tile) << level;
        return grid.first[level] + tile.y * ((grid.across + side - 1U) / side) + tile.x;
    }
};

// --- [COVERAGE]

struct Crossing {
    float2 at;
    float2 way;

    auto within(const float2 beside, const float radius) const -> float2 {
        const float2 from = at + beside;
        const float squared = metal::length_squared(way);
        const float along = metal::dot(from, way);
        const float missed = along * along - squared * (metal::length_squared(from) - radius * radius);
        const float root = metal::sqrt(metal::max(missed, 0.0F));
        return missed > 0.0F ? metal::saturate(float2(-root - along, root - along) / squared) : float2(0.0F);
    }

    auto disc(const float2 beside, const float radius) const -> float {
        const float2 passed = within(beside, radius);
        return passed.y - passed.x;
    }

    auto sheet(const float2 beside, const float2 half_side) const -> float {
        const float2 from = at + beside;
        const bool2 moving = metal::abs(way) > FLT_EPSILON;
        const float2 rate = 1.0F / metal::select(float2(1.0F), way, moving);
        const float2 one = (-half_side - from) * rate;
        const float2 other = (half_side - from) * rate;
        const float2 enter = metal::select(metal::select(float2(INFINITY), float2(-INFINITY), metal::abs(from) < half_side), metal::min(one, other), moving);
        const float2 leave = metal::select(float2(INFINITY), metal::max(one, other), moving);
        return metal::max(metal::min3(leave.x, leave.y, 1.0F) - metal::max3(enter.x, enter.y, 0.0F), 0.0F);
    }

    auto bell(const float deviations) const -> float {
        const float length = metal::length(way);
        const float2 heading = way / length;
        const float beside = deviations * wedge(heading, at);
        const float width = deviations * length;
        const float2 tails = normal_survival(deviations * metal::dot(at, heading) + width * within(float2(0.0F), 1.0F));
        return metal::exp(-0.5F * beside * beside) * (math_root_tau / width) * (tails.x - tails.y);
    }

    static constexpr constant float math_root_tau = 2.50662827F;
};

struct Placed_sprite {
    effect_sprite sprite;
    metal::float2x2 axes;
    metal::float2x2 inverse;
    float2 inner;
    float2 softness;
    float rim;
    float share;
    float solid;
    float round_solid;
    float round;
    float meters;
    float support;
    float tail;
    float opened MEANING("Radius of the disc a lens spreads it over, in pixels");
    float lensed MEANING("Share of it the opening of that lens shapes");

    static auto rounded(const effect_sprite_shape shape) -> bool { return shape == effect_sprite_shape_disc || shape == effect_sprite_shape_sphere || shape == effect_sprite_shape_gaussian; }

    [[gnu::always_inline]] static auto of(effect_sprite sprite, constant effect_sprites& drawing) -> Placed_sprite {
        const shading_camera_lens lens = drawing.view.camera.lens;
        const imaging_lens_focus focus = drawing.focus;
        const auto defocused = [&] {
            const imaging_lens camera{.projection = lens, .focus = focus};
            const float sharp = camera.sharp(float2(sprite.place) - float2(drawing.view.jitter));
            return float(lens.height) * imaging_lens_spread(focus) * metal::abs(sharp - inverse_distance(sprite.depth));
        };
        sprite.blur = focus.f_number > 0.0F && focus.sensor_height > 0.0F && focus.distance > focus.focal_length && sprite.depth > 0.0F ? defocused() : sprite.blur;
        const bool bell = sprite.shape == effect_sprite_shape_gaussian;
        const float support = bell ? drawing.support : 0.0F;
        const float4 stated = (bell ? support / stated_deviations : 1.0F) * float4(sprite.axes);
        const bool wide = metal::length_squared(stated.xy) >= metal::length_squared(stated.zw);
        const float2 longer = wide ? stated.xy : stated.zw;
        const float2 other = wide ? stated.zw : stated.xy;
        const float reach = metal::length(longer);
        const float2 along = reach > 0.0F ? longer / reach : float2(1.0F, 0.0F);
        const float2 beside(-along.y, along.x);
        const float height = metal::dot(other, beside);
        const bool ball = rounded(sprite.shape);
        const float soft = ball || sprite.shape == effect_sprite_shape_sheet ? sprite.softness : 0.0F;
        const float2 added = bell ? support * float2(bell_filter, 0.5F * sprite.blur) : float2(pixel_reach, 0.0F);
        const float2 whole = metal::sqrt(float2(reach * reach, height * height) + metal::length_squared(added));
        const float blur = bell ? 0.0F : sprite.blur;
        const float2 spread = whole + blur;
        const float2 one = along * spread.x;
        const float2 two = along * metal::dot(other, along) + beside * metal::copysign(spread.y, height);
        const metal::float2x2 axes = wide ? metal::float2x2(one, two) : metal::float2x2(two, one);
        const float area = metal::determinant(axes);
        const float2 least = 2.0F * metal::min(whole, blur);
        const float2 ramps = metal::min(metal::sqrt(least * least + soft * soft * whole * whole) / spread, 1.0F);
        const float rim = metal::sqrt(ramps.x * ramps.y);
        const float grown = whole.x * whole.y / (spread.x * spread.y);
        const float flat_side = 1.0F - 0.5F * soft;
        const float flat = grown * flat_side * flat_side;
        const float2 sides = 1.0F - 0.5F * ramps;
        const float planar = float(lens.size.y) / float(lens.height);
        const float focused = metal::sqrt(effect_sprite_area(sprite) * M_1_PI_F);
        const bool shaped = drawing.bokeh.iris.circumradius > 0.0F && sprite.blur > 0.0F;
        return {
            sprite,
            axes,
            metal::float2x2(float2(axes[1].y, -axes[0].y) / area, float2(-axes[1].x, axes[0].x) / area),
            wide ? whole / spread : (whole / spread).yx,
            wide ? ramps : ramps.yx,
            rim,
            reach * metal::abs(height) / (whole.x * whole.y),
            ball ? grown * soft_disc_share(soft) / soft_disc_share(rim) : flat / (sides.x * sides.y),
            4.0F * M_1_PI_F * flat / soft_disc_share(rim),
            ball ? 0.0F : metal::saturate(2.0F * blur / metal::sqrt(whole.x * whole.y) - 1.0F),
            planar * (lens.kind == shading_camera_projection_orthographic ? 1.0F : sprite.depth),
            support,
            metal::exp(-0.5F * support * support),
            sprite.blur + focused,
            shaped ? metal::saturate(2.0F * sprite.blur / metal::max(focused, pixel_reach) - 1.0F) : 0.0F
        };
    }

    auto shown() const -> bool { return sprite.shape == effect_sprite_shape_picture || sprite.shape == effect_sprite_shape_outline; }

    auto half_sides() const -> float2 { return 2.0F * pixel_reach + (rounded(sprite.shape) ? metal::sqrt(axes[0] * axes[0] + axes[1] * axes[1]) : metal::abs(axes[0]) + metal::abs(axes[1])); }

    auto bounds(const constant effect_bokeh& bokeh) const -> metal::float2x2 {
        const float2 place(sprite.place);
        const float2 before = place - float3(sprite.travel).xy;
        const float widest = lensed > 0.0F ? opened * bokeh.iris.circumradius * (1.0F + bokeh.iris.play) / metal::min(bokeh.iris.squeeze, 1.0F) + 2.0F * pixel_reach : 0.0F;
        const float2 beside = metal::max(half_sides(), widest);
        return metal::float2x2(metal::min(place, before) - beside, metal::max(place, before) + beside);
    }

    auto radius() const -> float { return meters * metal::sqrt(metal::abs(metal::determinant(axes)) * inner.x * inner.y); }

    auto bulge() const -> float { return sprite.shape == effect_sprite_shape_sphere ? radius() : 0.0F; }

    auto nearest() const -> float { return sprite.depth + metal::min(-float3(sprite.travel).z, 0.0F) - metal::dot(metal::abs(float2(sprite.slope)), half_sides()) - bulge(); }

    auto widths() const -> float2 { return float2(metal::length(float2(inverse[0].x, inverse[1].x)), metal::length(float2(inverse[0].y, inverse[1].y))); }

    auto rimmed(const float distance, const float width, const float soft, const float hard_edge) const -> float {
        const float resolved = metal::saturate(soft / width - 1.0F);
        const float hard = metal::saturate((hard_edge - distance) / width + 0.5F);
        const float eased = resolved > 0.0F ? 1.0F - metal::smoothstep(1.0F - soft, 1.0F, distance) : 0.0F;
        return metal::mix(hard, eased, resolved);
    }

    auto disc(const float2 at) const -> float {
        const float distance = metal::length(at);
        const float width = distance > 0.0F ? metal::length(at * inverse) / distance : widths().x;
        return rimmed(distance, width, rim, metal::sqrt(metal::max(soft_disc_share(rim) - width * width / 12.0F, 0.0F)));
    }

    auto sheet(const float2 at) const -> float {
        const float2 across = widths();
        const float2 edges = 1.0F - 0.5F * softness;
        return rimmed(metal::abs(at.x), across.x, softness.x, edges.x) * rimmed(metal::abs(at.y), across.y, softness.y, edges.y);
    }

    auto still(const float2 at) const -> float {
        const auto bell = [&] { return metal::max(metal::exp(-0.5F * support * support * metal::length_squared(at)) - tail, 0.0F) / (1.0F - tail * (1.0F + 0.5F * support * support)); };
        const auto flat = [&] { return metal::mix(solid * sheet(at), round > 0.0F ? round_solid * disc(at) : 0.0F, round); };
        return sprite.shape == effect_sprite_shape_gaussian ? bell() : rounded(sprite.shape) ? solid * disc(at) : flat();
    }

    auto swept(const Crossing crossing, const float2 beside) const -> float {
        constexpr metal::array<float, edge_taps> places{{-0.125F, 0.375F, -0.375F, 0.125F}};
        constexpr metal::array<float, edge_taps> rims{{0.22106F, 0.415873F, 0.584127F, 0.77894F}};
        const float discs = rounded(sprite.shape) ? solid : round * round_solid;
        const float sheets = rounded(sprite.shape) ? 0.0F : (1.0F - round) * solid;
        const auto tapped = [&](const uint tap, const float sum) {
            const float2 aside = places[tap] * beside;
            const float inside = 1.0F - rims[tap];
            const float round_part = discs > 0.0F ? discs * crossing.disc(aside, 1.0F - rim * inside) : 0.0F;
            return sum + round_part + (sheets > 0.0F ? sheets * crossing.sheet(aside, 1.0F - softness * inside) : 0.0F);
        };
        return sprite.shape == effect_sprite_shape_gaussian ? crossing.bell(support) / (1.0F - tail) : fold(Steps<edge_taps>(), 0.0F, tapped) / float(edge_taps);
    }

    auto covered(const Crossing crossing, const float2 travel) const -> float {
        const float length = metal::length(travel);
        const float2 across = widths();
        const float smooth = sprite.shape == effect_sprite_shape_gaussian ? 0.0F : rim / metal::max(across.x, across.y);
        const float sweeps = metal::saturate(0.5F * length / metal::max(smooth, 1.0F) - 1.0F);
        const Steps<edge_taps> taps(length > pixel_reach ? edge_taps : 1U);
        const auto stepped = [&](const uint tap, const float sum) { return sum + still(crossing.at + ((float(tap) + 0.5F) / float(taps.count)) * crossing.way); };
        const float held = sweeps < 1.0F ? fold(taps, 0.0F, stepped) / float(taps.count) : 0.0F;
        return sweeps > 0.0F ? metal::mix(held, swept(crossing, inverse * (float2(-travel.y, travel.x) / length)), sweeps) : held;
    }

    static constexpr constant float stated_deviations = 3.0F;
};

// --- [LAYERS]

struct Layer {
    float3 light;
    float opacity;
    float4 surface;
    float2 motion;
    float depth;
    uint number;
};

struct Seen {
    float3 light;
    float through;
    float4 surface;
    float2 motion;
    float depth;
    uint number;

    auto passing(const Layer layer) const -> Seen {
        const float left = through * (1.0F - layer.opacity);
        const bool reached = through > 0.5F && left <= 0.5F;
        return {
            light + through * layer.light,
            left,
            surface + float4(through * layer.surface.xyz, layer.surface.w),
            reached ? layer.motion : motion,
            reached ? layer.depth : depth,
            reached ? layer.number + 1U : number
        };
    }
};

struct Stack {
    Seen seen;
    uint waiting = 0U;
    metal::array<Layer, waiting_layers> layers;

    auto add(const Layer layer) -> void {
        const auto held = [&] {
            const bool full = waiting == waiting_layers;
            const Layer first = layers[0];
            const uint kept = full ? waiting - 1U : waiting;
            each(Steps<waiting_layers - 1U>(full ? kept : 0U), [&](const uint index) { layers[index] = layers[index + 1U]; });
            const bool ahead = full && layer.depth < first.depth;
            seen = full ? seen.passing(ahead ? layer : first) : seen;
            const Layer next = ahead ? first : layer;
            const uint place = partition_point<3U>(0U, kept, [&](const uint index) { return layers[index].depth <= next.depth; });
            each(Steps<waiting_layers - 1U>(kept - place), [&](const uint index) { layers[kept - index] = layers[kept - index - 1U]; });
            layers[place] = next;
            waiting = kept + 1U;
        };
        const bool shows = layer.opacity > 0.0F || metal::any(layer.light != 0.0F);
        (shows && sprite_order == uint(effect_sprite_order_pixel)) ? held() : void(seen = shows ? seen.passing(layer) : seen);
    }

    auto finish() -> void {
        each(Steps<waiting_layers>(sprite_order == uint(effect_sprite_order_pixel) ? waiting : 0U), [&](const uint index) { seen = seen.passing(layers[index]); });
        waiting = 0U;
    }
};

struct Pixel_sight {
    float2 place;
    float2 screen;
    float behind;
    float stretch;
    graphics::shading::Transported<> whole;
};

struct Surrounding_volumes {
    metal::texture2d<float, metal::access::read> light;
    metal::texture2d<float, metal::access::read> transmission;
    Froxels slices;

    [[gnu::always_inline]] auto sight(const uint2 pixel, const shading_camera_view view, const float behind) const -> Pixel_sight {
        const float2 place = graphics::shading::sample_position(pixel);
        const float3 toward = direction(view.camera.lens, place - float2(view.jitter));
        return {
            place,
            place / extent_of(view.camera.lens),
            behind,
            metal::length(toward) / view_depth(view.camera.lens, toward),
            {read_or(light, pixel, float4(0.0F)).rgb, read_or(transmission, pixel, float4(1.0F)).rgb, 0.0F}
        };
    }

    auto before(const Pixel_sight sight, const float depth) const -> graphics::shading::Transported<> {
        const float distance = depth * sight.stretch;
        const auto found = [&] {
            return metal::is_null_texture(light) ? slices(sight.screen, distance) : slices.fitted(sight.whole, sight.screen, distance, metal::min(sight.behind * sight.stretch, slices.record.reach));
        };
        return metal::is_null_texture(slices.light) ? graphics::shading::Transported<>{float3(0.0F), float3(1.0F), 0.0F} : found();
    }
};

struct Sprite_painter {
    constant effect_sprites& drawing;
    metal::texture2d_array<float> pictures;
    Surrounding_volumes volumes;

    MEANING("Mean of a picture over its piece, or the share of the piece an outline fills") auto averaged(const Placed_sprite& placed) const -> float4 {
        constexpr metal::sampler sheet(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
        constexpr float widest_level = 16.0F;
        constexpr uint area_side = 5U;
        const uint picture = placed.sprite.picture;
        const auto filled = [&] {
            const auto tapped = [&](const uint tap, const float held) {
                const float2 at = (float2(uint2(tap % area_side, tap / area_side)) + 0.5F) / float(area_side);
                const float found = pictures.sample(sheet, at, picture, metal::gradient2d(float2(1.0F / float(area_side), 0.0F), float2(0.0F, 1.0F / float(area_side)))).r;
                return held + metal::saturate(0.5F - 0.5F * float(area_side) * found);
            };
            return float4(fold(Steps<area_side * area_side>(), 0.0F, tapped) / float(area_side * area_side));
        };
        return placed.sprite.shape == effect_sprite_shape_outline ? filled() : pictures.sample(sheet, float2(0.5F), picture, metal::level(widest_level));
    }

    auto pictured(const Placed_sprite& placed, const Crossing crossing, const float2 travel) const -> float4 {
        constexpr metal::sampler sheet(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float reach = metal::length(travel);
        const Steps<effect_sprite_tap_limit> taps(metal::clamp(uint(metal::ceil(0.5F * reach / metal::max(placed.sprite.blur, 1.0F))), 1U, metal::max(drawing.taps, 1U)));
        const float footprint = metal::max(1.25F * placed.sprite.blur, 1.0F);
        const metal::float2x2 steps(footprint * placed.inverse[0] / placed.inner, footprint * placed.inverse[1] / placed.inner);
        const float2 widths = metal::abs(steps[0]) + metal::abs(steps[1]);
        const bool outline = placed.sprite.shape == effect_sprite_shape_outline;
        const uint picture = placed.sprite.picture;
        const float4 mean = placed.round > 0.0F ? averaged(placed) : float4(0.0F);
        const float4 sum = fold(taps, float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 place = crossing.at + crossing.way * ((float(tap) + 0.5F) / float(taps.count));
            const float2 at = place / placed.inner;
            const float4 found = pictures.sample(sheet, 0.5F * at + 0.5F, picture, metal::gradient2d(0.5F * steps[0], 0.5F * steps[1]));
            const float2 inside = metal::saturate((1.0F - metal::abs(at)) / widths + 0.5F);
            const float beyond = metal::length(metal::max(metal::abs(at) - 1.0F, 0.0F));
            const float outlined = metal::saturate(0.5F - (found.r + beyond) / (0.5F * (widths.x + widths.y)));
            const float2 ends = metal::min(2.0F * inside, 1.0F);
            const float4 sharp = outline ? float4(outlined * ends.x * ends.y) : found * (inside.x * inside.y);
            return held + (placed.round > 0.0F ? metal::mix(sharp, placed.round_solid * placed.disc(place) * mean, placed.round) : sharp);
        });
        return sum / float(taps.count);
    }

    MEANING("The sprite as the opening of the lens spreads it, with all its light. The edges a move crosses are as wide as one step of it, so the discs along it join") auto opened(
        const Placed_sprite& placed, const float2 offset, const float2 travel) const -> float4 {
        const effect_bokeh bokeh = drawing.bokeh;
        const imaging_iris iris = bokeh.iris;
        const float4 sides(placed.sprite.axes);
        const float4 light = placed.shown() ? 4.0F * metal::abs(wedge(sides.xy, sides.zw)) * averaged(placed) : float4(effect_sprite_area(placed.sprite));
        const float3 radii = iris_radii(placed.opened, bokeh.fringe);
        const float inner = metal::max(1.0F - bokeh.rim_width, iris.obstruction);
        const float ring = safe_div(1.0F - inner * inner, 1.0F - iris.obstruction * iris.obstruction);
        const float4 area = iris_area(iris) * iris_channels(radii * radii) * float4(float3(1.0F + bokeh.rim * ring), 1.0F);
        const float2 place = 2.0F * float2(placed.sprite.place) / extent_of(drawing.view.camera.lens) - 1.0F;
        const Steps<lens_taps> taps(metal::ceil(2.0F * metal::length(travel) / placed.opened) + 1.0F);
        const float2 stride = travel / float(taps.count);
        const float4 sum = fold(taps, float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 at = offset + (float(tap) + 0.5F) * stride;
            return held + bokeh(at, placed.opened, metal::max(metal::abs(metal::dot(safe_normalize(at), stride)), 1.0F), place);
        });
        return safe_div(light * sum, area * float(taps.count));
    }

    auto painted(const effect_sprite& sprite, const Pixel_sight sight) const -> Layer {
        const Placed_sprite placed = Placed_sprite::of(sprite, drawing);
        const float3 travel(sprite.travel);
        const float2 offset = sight.place - float2(sprite.place);
        const Crossing crossing{placed.inverse * offset, placed.inverse * travel.xy};
        const float past = metal::saturate(safe_div(-metal::dot(crossing.at, crossing.way), metal::length_squared(crossing.way)));
        const float2 middle = crossing.at + past * crossing.way;
        const float height = metal::sqrt(metal::max(1.0F - metal::length_squared(middle), 0.0F));
        const bool ball = placed.sprite.shape == effect_sprite_shape_sphere;
        const float depth = sprite.depth - past * travel.z + metal::dot(float2(sprite.slope), offset + past * travel.xy) - height * placed.bulge();
        const float before = drawing.contact > 0.0F ? metal::saturate((sight.behind - depth) / drawing.contact) : float(depth <= sight.behind);
        const auto kept = [&] {
            const auto exposed = [&](const float2 moments) {
                const float2 way = (moments.y - moments.x) * travel.xy;
                const Crossing part{crossing.at + moments.x * crossing.way, (moments.y - moments.x) * crossing.way};
                const float lensed = placed.lensed > 0.0F ? placed.lensed * metal::saturate(2.0F - metal::length(way) / (float(lens_taps) * placed.opened)) : 0.0F;
                const auto shaped = [&] { return opened(placed, offset + moments.x * travel.xy, way); };
                const auto drawn = [&] { return placed.share * (placed.shown() ? pictured(placed, part, way) : float4(placed.covered(part, way))); };
                return lensed <= 0.0F ? drawn() : lensed >= 1.0F ? shaped() : metal::mix(drawn(), shaped(), lensed);
            };
            const float4 paint = before * effect_flash(drawing.flash)(exposed);
            const float2 side = safe_normalize(placed.axes[0]) * middle.x + safe_normalize(placed.axes[1]) * middle.y;
            const float3 normal(side.x, -side.y, height);
            const float lit = ball ? metal::mix(metal::saturate(metal::dot(normal, float3(drawing.sun))), 1.0F, drawing.fill) : 1.0F;
            const float cover = sprite.opacity * paint.a;
            const float opacity = metal::saturate(cover);
            const auto front = volumes.before(sight, depth);
            return Layer{
                front.transmission * (lit / metal::max(cover, 1.0F) * float3(sprite.light) * paint.rgb) + opacity * front.radiance,
                opacity,
                ball ? float4(opacity * normal, 2.0F * height * placed.radius() * paint.a) : float4(0.0F),
                travel.xy,
                depth,
                sprite.number
            };
        };
        return before > 0.0F ? kept() : Layer{float3(0.0F), 0.0F, float4(0.0F), float2(0.0F), depth, sprite.number};
    }
};

// --- [TILES]

struct Sprite_pictures {
    metal::texture2d<float, metal::access::read_write> picture;
    metal::texture2d<float, metal::access::read_write> nearest;
    metal::texture2d<float, metal::access::read_write> surface;
    metal::texture2d<float, metal::access::read_write> motion;
    metal::texture2d<uint, metal::access::read_write> identity;

    auto begun(const float behind) const -> Seen { return {float3(0.0F), 1.0F, float4(0.0F), float2(0.0F), behind, 0U}; }

    auto resumed(const uint2 at, const float behind) const -> Seen {
        const float4 held = picture.read(at);
        return {
            held.rgb,
            held.a,
            metal::is_null_texture(surface) ? float4(0.0F) : surface.read(at),
            metal::is_null_texture(motion) ? float2(0.0F) : motion.read(at).xy,
            metal::is_null_texture(nearest) ? behind : nearest.read(at).r,
            metal::is_null_texture(identity) ? 0U : identity.read(at).r
        };
    }

    auto store(const Seen seen, const float4 color, const uint2 at) const -> void {
        picture.write(color, at);
        write_bound(nearest, float4(seen.depth), at);
        write_bound(surface, seen.surface, at);
        write_bound(motion, float4(seen.motion, 0.0F, 0.0F), at);
        write_bound(identity, uint4(seen.number), at);
    }
};

struct Tile_window {
    metal::array<uint, effect_sprite_level_limit> taken;
    uint count;
    uint next;
};

struct Tile_scratch {
    threadgroup metal::array<uint2, effect_sprite_level_limit>& lists;
    threadgroup metal::array<uint, effect_sprite_level_limit>& numbers;
    threadgroup metal::array<uint, window_sprites>& sprites;
    threadgroup metal::array<ulong, window_sprites>& masks;
    threadgroup metal::atomic_uint& open;
};

struct Tile_walk {
    const device effect_sprite* sprites;
    const device uint2* ranked;
    const device uint2* entries;
    const device uint* starts;
    constant effect_sprite_grid& grid;
    Tile_scratch scratch;
    uint2 tile;
    uint lane;

    template <typename Value>
    [[gnu::always_inline]] auto shared_by_list(threadgroup metal::array<Value, effect_sprite_level_limit>& held, const Value value) const -> metal::array<Value, effect_sprite_level_limit> {
        lane < grid.levels ? void(held[lane] = value) : void();
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const metal::array<Value, effect_sprite_level_limit> all = held;
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return all;
    }

    auto opened(const uint first_rank) const -> metal::array<uint2, effect_sprite_level_limit> {
        const auto listed = [&] {
            const uint place = Crossed_tiles::tile_place(tile >> lane, lane, grid);
            const uint last = starts[place + 1U];
            return uint2(partition_point(starts[place], last, [&](const uint at) { return entries[at].y < first_rank; }), last);
        };
        return shared_by_list(scratch.lists, lane < grid.levels ? listed() : uint2(0U));
    }

    auto window(const metal::array<uint2, effect_sprite_level_limit> lists) const -> Tile_window {
        const Steps<effect_sprite_level_limit> levels(grid.levels);
        const uint even = window_sprites / grid.levels;
        const auto left = [&](const uint level) { return lists[level].y - lists[level].x; };
        const uint2 short_lists = fold(levels, uint2(0U), [&](const uint level, const uint2 held) { return left(level) > even ? held : held + uint2(1U, left(level)); });
        const uint crowded = grid.levels - short_lists.x;
        const uint most = crowded > 0U ? (window_sprites - short_lists.y) / crowded : window_sprites;
        const bool ends = lane < grid.levels && left(lane) > most;
        const auto ranks = shared_by_list(scratch.numbers, ends ? entries[lists[lane].x + most - 1U].y : UINT_MAX);
        const uint last = fold(levels, UINT_MAX, [&](const uint level, const uint held) { return metal::min(held, ranks[level]); });
        const auto taking = [&] {
            const uint2 list = lists[lane];
            return partition_point(list.x, metal::min(list.y, list.x + most), [&](const uint at) { return entries[at].y <= last; }) - list.x;
        };
        const auto taken = shared_by_list(scratch.numbers, lane < grid.levels ? taking() : 0U);
        const uint count = fold(levels, 0U, [&](const uint level, const uint held) { return held + taken[level]; });
        return {taken, count, last};
    }

    auto mask(const metal::float2x2 bounds) const -> ulong {
        const float2 corner = float2(tile * uint(effect_sprite_tile));
        const int2 first = int2(metal::clamp(metal::floor(bounds[0] - corner), 0.0F, float(effect_sprite_tile)));
        const int2 last = int2(metal::clamp(metal::ceil(bounds[1] - corner), 0.0F, float(effect_sprite_tile)));
        constexpr ulong columns = 0x0101010101010101UL;
        const auto below = [](const int count) { return count < 8 ? (1UL << ulong(count)) - 1UL : 0xFFUL; };
        const auto rows = [](const int count) { return count < 8 ? (1UL << ulong(8 * count)) - 1UL : ~0UL; };
        const ulong across = metal::all(last > first) ? below(last.x) & ~below(first.x) : 0UL;
        return (across * columns) & rows(last.y) & ~rows(first.y);
    }

    auto merge(const metal::array<uint2, effect_sprite_level_limit> lists, const Tile_window& window, constant effect_sprites& drawing) const -> void {
        const Steps<effect_sprite_level_limit> levels(grid.levels);
        each(Steps<window_sprites / tile_threads>((metal::subsat(window.count, lane) + tile_threads - 1U) / tile_threads), [&](const uint turn) {
            const uint2 found = fold(levels, uint2(0U, lane + turn * tile_threads), [&](const uint level, const uint2 held) {
                return held.x == level && held.y >= window.taken[level] ? uint2(level + 1U, held.y - window.taken[level]) : held;
            });
            const uint rank = entries[lists[found.x].x + found.y].y;
            const uint place = fold(levels, found.y, [&](const uint level, const uint held) {
                const uint from = lists[level].x;
                const auto before = [&](const uint at) { return entries[from + at].y < rank; };
                return level == found.x ? held : held + partition_point<10U>(0U, window.taken[level], before);
            });
            const uint sprite = ranked[rank].y;
            scratch.sprites[place] = sprite;
            scratch.masks[place] = mask(Placed_sprite::of(sprites[sprite], drawing).bounds(drawing.bokeh));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }

    auto any_open(const bool open) const -> bool {
        lane == 0U ? metal::atomic_store_explicit(&scratch.open, 0U, metal::memory_order_relaxed) : void();
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        metal::atomic_fetch_or_explicit(&scratch.open, uint(open), metal::memory_order_relaxed);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return metal::atomic_load_explicit(&scratch.open, metal::memory_order_relaxed) != 0U;
    }
};

struct Tile_state {
    metal::array<uint2, effect_sprite_level_limit> lists;
    bool open;
    bool left;
    uint next;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto drawn(const thread Tile_walk& walk,
    const thread Sprite_painter& painter,
    const thread Sprite_pictures& pictures,
    const metal::texture2d<float, metal::access::read> scene,
    const uint2 pixel,
    const Pixel_sight& sight,
    const Seen begun,
    const uint first_rank) -> uint {
    const bool inside = metal::all(pixel < uint2(walk.grid.across, walk.grid.down));
    const float finished = painter.drawing.finished;
    Stack stack{begun, 0U, {}};
    const auto open = [&] { return inside && stack.seen.through > finished; };
    const auto remaining = [&](const metal::array<uint2, effect_sprite_level_limit> lists) {
        return fold(Steps<effect_sprite_level_limit>(walk.grid.levels), false, [&](const uint level, const bool held) { return held || lists[level].x < lists[level].y; });
    };
    const auto opened = walk.opened(first_rank);
    const Tile_state last = fold(
        Steps<windows_a_round>(),
        Tile_state{opened, true, remaining(opened), first_rank},
        [&](const uint, const Tile_state held) {
            const Tile_window window = walk.window(held.lists);
            walk.merge(held.lists, window, painter.drawing);
            each(Steps<window_sprites>(window.count), [&](const uint index) {
                const bool met = (walk.scratch.masks[index] >> ulong(walk.lane) & 1UL) != 0UL && open();
                met ? stack.add(painter.painted(walk.sprites[walk.scratch.sprites[index]], sight)) : void();
            });
            Tile_state next{held.lists, walk.any_open(open()), false, window.next + 1U};
            each(Steps<effect_sprite_level_limit>(walk.grid.levels), [&](const uint level) { next.lists[level].x += window.taken[level]; });
            next.left = remaining(next.lists);
            return next;
        },
        [](const Tile_state held) { return held.open && held.left; });
    stack.finish();
    const bool waits = last.open && last.left && walk.grid.last == 0U;
    const Seen seen = stack.seen;
    const auto stored = [&] {
        const float4 back = read_or(scene, pixel, float4(0.0F));
        const float4 finished_color(seen.light + seen.through * (sight.whole.radiance + sight.whole.transmission * back.rgb),
            1.0F - seen.through * graphics::shading::channel_mean(sight.whole.transmission) * (1.0F - back.a));
        pictures.store(seen, waits ? float4(seen.light, seen.through) : finished_color, pixel);
    };
    inside ? stored() : void();
    return waits ? last.next : 0U;
}

inline auto meters_behind(const metal::texture2d<float, metal::access::read> depth, const uint2 pixel, const shading_camera_depth coding) -> float {
    return metal::is_null_texture(depth) ? INFINITY : coding(depth.read(pixel).r);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ORDER]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void effect_sprites_visible(device uint* const kept [[buffer(0)]],
    const device effect_sprite* const sprites [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant effect_sprite_grid& grid [[buffer(3)]],
    constant effect_sprites& drawing [[buffer(4)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    const auto seen = [&] {
        const effect_sprite sprite = sprites[index];
        const Placed_sprite placed = Placed_sprite::of(sprite, drawing);
        const metal::float2x2 bounds = placed.bounds(drawing.bokeh);
        const float2 extent(float(grid.across), float(grid.down));
        const bool shown = sprite.depth > 0.0F && metal::isfinite(sprite.depth) && placed.share > 0.0F && present(float4(bounds[0], bounds[1]))
                           && (sprite.opacity > 0.0F || metal::any(float3(sprite.light) != 0.0F)) && metal::all(bounds[1] > 0.0F && bounds[0] < extent);
        const auto hidden = [&] {
            const uint2 first = uint2(metal::clamp(bounds[0], 0.0F, extent - 1.0F));
            const uint2 span = uint2(metal::clamp(bounds[1], 0.0F, extent - 1.0F)) - first + 1U;
            const auto farthest = [&](const uint at, const float held) { return metal::max(held, meters_behind(depth, first + uint2(at % span.x, at / span.x), drawing.view.depth)); };
            return metal::all(span <= small_side) && placed.nearest() > fold(Steps<small_side * small_side>(span.x * span.y), 0.0F, farthest);
        };
        return shown && (metal::is_null_texture(depth) || !hidden());
    };
    index < count ? void(kept[index] = uint(seen())) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void effect_sprites_depths(device uint2* const pairs [[buffer(0)]],
    device uint& visible [[buffer(1)]],
    const device effect_sprite* const sprites [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const bool held = index < count && sums[index + 1U] != sums[index];
    held ? void(pairs[sums[index]] = uint2(as_type<uint>(sprites[index].depth), index)) : void();
    index == 0U ? void(visible = sums[count]) : void();
}

// --- [TILES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void effect_sprites_crossings(device uint* const crossings [[buffer(0)]],
    const device effect_sprite* const sprites [[buffer(1)]],
    const device uint2* const ranked [[buffer(2)]],
    constant uint& visible [[buffer(3)]],
    constant effect_sprite_grid& grid [[buffer(4)]],
    constant effect_sprites& drawing [[buffer(5)]],
    const uint rank [[thread_position_in_grid]]) {
    const auto crossed = [&] { return Crossed_tiles::of(Placed_sprite::of(sprites[ranked[rank].y], drawing).bounds(drawing.bokeh), grid).count(); };
    rank < visible ? void(crossings[rank] = crossed()) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void effect_sprites_list(device uint2* const entries [[buffer(0)]],
    device uint& total [[buffer(1)]],
    const device effect_sprite* const sprites [[buffer(2)]],
    const device uint2* const ranked [[buffer(3)]],
    const device uint* const firsts [[buffer(4)]],
    constant uint& visible [[buffer(5)]],
    constant effect_sprite_grid& grid [[buffer(6)]],
    constant effect_sprites& drawing [[buffer(7)]],
    const uint rank [[thread_position_in_grid]]) {
    const auto listed = [&] {
        const Crossed_tiles crossed = Crossed_tiles::of(Placed_sprite::of(sprites[ranked[rank].y], drawing).bounds(drawing.bokeh), grid);
        each(Steps<effect_sprite_tile_limit>(crossed.count()), [&](const uint tile) { entries[firsts[rank] + tile] = uint2(crossed.place(tile, grid), rank); });
    };
    rank < visible ? listed() : void();
    rank == 0U ? void(total = firsts[visible]) : void();
}

// --- [DRAWING]

[[kernel, required_threads_per_threadgroup(effect_sprite_tile, effect_sprite_tile, 1)]] void effect_sprites_draw(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> nearest [[texture(1)]],
    metal::texture2d<float, metal::access::read_write> surface [[texture(2)]],
    metal::texture2d<float, metal::access::read_write> motion [[texture(3)]],
    metal::texture2d<uint, metal::access::read_write> identity [[texture(4)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(5)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(6)]],
    const metal::texture2d_array<float> sheets [[texture(7)]],
    const metal::texture2d<float, metal::access::read> light [[texture(8)]],
    const metal::texture2d<float, metal::access::read> transmission [[texture(9)]],
    const metal::texture3d<float> froxel_light [[texture(10)]],
    const metal::texture3d<float> froxel_transmission [[texture(11)]],
    device uint2* const waiting [[buffer(0)]],
    device metal::atomic_uint& waits [[buffer(1)]],
    const device effect_sprite* const sprites [[buffer(2)]],
    const device uint2* const ranked [[buffer(3)]],
    const device uint2* const entries [[buffer(4)]],
    const device uint* const starts [[buffer(5)]],
    const device uint2* const resumed [[buffer(6), function_constant(resumes)]],
    constant uint& count [[buffer(7)]],
    constant effect_sprite_grid& grid [[buffer(8)]],
    constant effect_sprites& drawing [[buffer(9)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint thread_index [[thread_index_in_threadgroup]]) {
    threadgroup metal::array<uint2, effect_sprite_level_limit> lists;
    threadgroup metal::array<uint, effect_sprite_level_limit> numbers;
    threadgroup metal::array<uint, window_sprites> listed;
    threadgroup metal::array<ulong, window_sprites> masks;
    threadgroup metal::atomic_uint open;
    const uint columns = (grid.across + effect_sprite_tile - 1U) / effect_sprite_tile;
    const auto painted = [&] {
        const uint2 work = resumes ? resumed[group] : uint2(group % columns | (group / columns) << 16U, 0U);
        const uint2 tile(work.x & 0xFFFFU, work.x >> 16U);
        const Tile_walk walk{sprites, ranked, entries, starts, grid, {lists, numbers, listed, masks, open}, tile, thread_index};
        const Sprite_pictures pictures{picture, nearest, surface, motion, identity};
        const uint2 pixel = tile * uint(effect_sprite_tile) + uint2(thread_index % effect_sprite_tile, thread_index / effect_sprite_tile);
        const uint2 held = metal::min(pixel, uint2(grid.across, grid.down) - 1U);
        const float behind = meters_behind(depth, held, drawing.view.depth);
        const Seen begun = resumes ? pictures.resumed(held, behind) : pictures.begun(behind);
        const Sprite_painter painter{drawing, sheets, {light, transmission, {froxel_light, froxel_transmission, drawing.froxels}}};
        const uint next = drawn(walk, painter, pictures, scene, pixel, painter.volumes.sight(held, drawing.view, behind), begun, work.y);
        const auto wait = [&] { waiting[metal::atomic_fetch_add_explicit(&waits, 1U, metal::memory_order_relaxed)] = uint2(work.x, next); };
        thread_index == 0U && next > 0U ? wait() : void();
    };
    group < count ? painted() : void();
}
