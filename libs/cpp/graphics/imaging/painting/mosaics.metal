#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "mosaics.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint mosaic_summed [[function_constant(mosaic_constant_summed)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mosaic_frame {
    float2 scale;

    auto origin(const uint2 slots) const -> int2 {
        const float2 padding = metal::max(metal::floor(0.5F * (float2(slots) - metal::ceil(1.0F / scale))) - 1.0F, 1.0F);
        return int2(metal::floor(-0.5F / scale) - padding);
    }

    auto uv(const float2 site) const -> float2 { return site * scale + 0.5F; }
};

struct Cut {
    float distance;
    float2 slope;

    auto nearer(const Cut other) const -> Cut { return other.distance < distance ? other : *this; }
};

struct Contours {
    metal::texture2d<float, metal::access::read> lines;
    float2 scale;

    struct Line {
        float2 way;
        float2 across;

        auto distance() const -> float { return metal::length(way); }
    };

    static auto over(const metal::texture2d<float, metal::access::read> lines, const float2 extent) -> Contours {
        return {lines, metal::is_null_texture(lines) ? float2(1.0F) : extent / float2(texture_extent(lines))};
    }

    auto bound() const -> bool { return !metal::is_null_texture(lines); }

    auto nearest(const float2 place) const -> Line {
        constexpr float reach = 0.75F;
        const float4 line = clamped(lines, int2(metal::floor(place)));
        const float2 from = place - line.xy;
        const float beside = metal::max(metal::abs(wedge(line.zw, from)) - reach, 0.0F);
        return {metal::any(line.zw != 0.0F) ? float2(metal::dot(from, line.zw), beside) : float2(INFINITY), line.zw};
    }

    auto cut(const float2 point) const -> Cut {
        const auto measured = [&] {
            const Line line = nearest(point / scale);
            return Cut{line.distance() * scale.x, metal::copysign(1.0F, line.way.x) * line.across};
        };
        return bound() ? measured() : Cut{INFINITY, float2(0.0F)};
    }

    auto part(const float2 from, const float2 to) const -> bool {
        struct Walk {
            float at;
            bool crossed;
        };

        const auto met = [&] {
            const float2 way = (to - from) / scale;
            const float length = metal::length(way);
            const float2 course = safe_normalize(way);
            const auto stepped = [&](const uint, const Walk held) {
                const Line line = nearest(from / scale + held.at * course);
                const float next = metal::min(held.at + metal::max(line.distance(), 1.0F), length);
                const float passed = line.way.x + (next - held.at) * metal::dot(course, line.across);
                return Walk{next, line.way.y < 1.0F && line.way.x * passed < 0.0F};
            };
            return fold(Steps<64U>(), Walk{0.0F, false}, stepped, [&](const Walk held) { return !held.crossed && held.at < length; }).crossed;
        };
        return bound() && met();
    }
};

struct Tessera {
    float2 middle;
    float2 half_extent;
    float2 along;

    auto laid() const -> bool { return half_extent.x > 0.0F && half_extent.y > 0.0F; }

    auto framed(const float2 offset) const -> float2 { return float2(metal::dot(offset, along), wedge(along, offset)); }

    auto turned(const float2 local) const -> float2 { return local.x * along + local.y * float2(-along.y, along.x); }

    auto apart(const float2 offset) const -> float {
        const float2 shares = metal::abs(framed(offset)) / half_extent;
        return metal::max(shares.x, shares.y);
    }

    auto side_facing(const float2 offset) const -> float2 {
        const float2 local = framed(offset);
        const float2 shares = metal::abs(local) / half_extent;
        return turned(shares.x > shares.y ? float2(metal::copysign(1.0F, local.x), 0.0F) : float2(0.0F, metal::copysign(1.0F, local.y)));
    }
};

struct Tessera_field {
    float2 extent;
    float2 scale;
    int2 texels;

    Tessera_field(const uint2 size, const imaging_mosaic_laying record)
        : extent(record.extent), scale(extent / float2(size)), texels(int2(size)) {}

    auto middle(const int2 cell) const -> float2 { return (float2(cell) + 0.5F) * scale; }

    auto cell(const float2 point) const -> int2 { return int2(metal::floor(point / scale)); }

    auto holds(const int2 cell) const -> bool { return metal::all(cell >= 0 && cell < texels); }

    auto number(const int2 cell) const -> uint { return 1U + uint(cell.y * texels.x + cell.x); }

    auto stored(const Tessera tessera) const -> uint4 {
        const half2 shares = half2(tessera.half_extent / metal::min(extent.x, extent.y));
        return uint4(as_type<uint2>(tessera.middle / extent), as_type<uint>(shares), metal::pack_float_to_snorm2x16(tessera.along));
    }

    auto read(const metal::texture2d<uint, metal::access::read> sites, const uint2 at) const -> Tessera {
        const uint4 held = sites.read(at);
        return {as_type<float2>(held.xy) * extent, float2(as_type<half2>(held.z)) * metal::min(extent.x, extent.y), metal::unpack_snorm2x16_to_float(held.w)};
    }

    auto read(const metal::texture2d<uint, metal::access::read> sites, const uint number) const -> Tessera {
        return read(sites, uint2((number - 1U) % uint(texels.x), (number - 1U) / uint(texels.x)));
    }

    template <typename Owner>
    auto nearest(const metal::texture2d<uint, metal::access::read> sites, const Contours contours, const float2 point, const int stride, const Owner owner) const -> uint {
        struct Nearest {
            float distance;
            uint number;
        };

        constexpr float hidden = 0x1p10F;
        return fold(Steps<9U>(), Nearest{INFINITY, 0U}, [&](const uint index, const Nearest held) {
            const int2 at = cell(point) + stride * (int2(uint2(index % 3U, index / 3U)) - 1);
            const uint number = holds(at) ? owner(at) : 0U;
            const auto measured = [&] {
                const Tessera tessera = read(sites, number);
                const float apart = tessera.apart(point - tessera.middle);
                const float seen = apart < held.distance && contours.part(point, tessera.middle) ? apart + hidden : apart;
                return seen < held.distance ? Nearest{seen, number} : held;
            };
            return number != 0U && number != held.number ? measured() : held;
        }).number;
    }
};

struct Placed_lamp {
    Sheet_light lamp;
    float light;

    [[gnu::always_inline]] static auto over(const imaging_mosaic_setting setting, const float2 place) -> Placed_lamp {
        const auto near = [&] {
            const float3 way = setting.distance * setting.lamp.direction() - float3(place, 0.0F);
            const float falloff = metal::powr(setting.distance / metal::length(way), 3.0F);
            const float light = metal::mix(falloff, 1.0F, setting.lamp.ambient);
            return Placed_lamp{with<&Sheet_light::toward, &Sheet_light::ambient>(setting.lamp, packed_float3(way), safe_div(setting.lamp.ambient, light)), light};
        };
        return setting.distance > 0.0F ? near() : Placed_lamp{setting.lamp, 1.0F};
    }

    auto operator()(const float3 color, const float2 slope, const float roughness, const float metallic) const -> float3 {
        constexpr float binder = 1.5F;
        const auto mirror = [&](const float cosine) {
            return metal::mix(float3(dielectric_fresnel(cosine, binder)), color + (1.0F - color) * metal::powr(1.0F - metal::saturate(cosine), 5.0F), metallic);
        };
        return light * ((1.0F - metallic) * lamp.shade(slope) * color + lamp.highlight(slope, roughness, mirror));
    }
};

struct Mosaic_relief {
    float mortar;
    float2 face;
    float2 bed;
    float height;
    float light;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto mean_color(const float4 stored) -> float4 { return stored.a > 0.0F ? float4(stored.rgb, metal::saturate(stored.a)) : float4(0.0F); }

inline auto laid_point(const imaging_mosaic_laying record, const uint2 position) -> float2 { return shading::sample_position(position + uint2(record.origin.x, record.origin.y)); }

inline auto place_in(const imaging_mosaic_laying record, const uint2 position) -> float2 {
    return (laid_point(record, position) - 0.5F * float2(record.extent)) / metal::min(record.extent.x, record.extent.y);
}

inline auto summed(const device imaging_mosaic_sum& sum) -> float4 {
    return float4(float(wide_sum(sum.lanes[0])), float(wide_sum(sum.lanes[1])), float(wide_sum(sum.lanes[2])), float(wide_sum(sum.lanes[3])));
}

[[gnu::always_inline]] inline auto set_face(const imaging_mosaic_setting setting, const float mirrored) -> imaging_mosaic_face {
    const imaging_mosaic_face stone = setting.stone;
    const imaging_mosaic_face gold = setting.gold;
    const float3 shares = metal::mix(float3(stone.facing, stone.tilt, stone.roughness), float3(gold.facing, gold.tilt, gold.roughness), mirrored);
    return {packed_float2(metal::mix(float2(stone.lean), float2(gold.lean), mirrored)), shares.x, shares.y, shares.z};
}

[[gnu::always_inline]] inline auto set_relief(const Mosaic_piece piece, const imaging_mosaic_setting setting, const imaging_mosaic_face held, const float side, const float2 place) -> Mosaic_relief {
    const float half_joint = 0.5F * side * setting.joint;
    const float bevel = side * setting.bevel;
    const float room = half_joint + 0.5F * piece.band;
    const float from = piece.distance + 0.5F * piece.band;
    const float mortar = room > 0.0F ? metal::saturate(metal::min(0.5F, room - from) + metal::min(0.5F, room + from)) : 0.0F;
    const float across = room > 0.0F ? metal::saturate(from / room) : 1.0F;
    const float rim = bevel > 0.0F ? metal::saturate((piece.distance - half_joint) / bevel) : 1.0F;
    const float3 draws = normal_draws(int2(int(piece.number), 0), setting.seed).xyz;
    const float2 mirroring = normal_slope(safe_normalize(float3(setting.hung) - float3(place, 0.0F)) + float3(0.0F, 0.0F, 1.0F));
    const float2 set = float2(held.lean) + held.facing * mirroring + held.tilt * draws.xy;
    const float2 face = metal::saturate(metal::length(piece.slope)) * set + setting.incline * (1.0F - rim * rim * (3.0F - 2.0F * rim)) * piece.slope;
    const float raised = setting.incline * bevel * rim * (1.0F - rim * rim * (1.0F - 0.5F * rim));
    const float crowned = setting.crown * room * (1.0F - across * across);
    return {mortar, face, -2.0F * setting.crown * across * piece.slope, metal::mix(raised, crowned, mortar), setting.variation * draws.z};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void cell_means(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const bool across = output.get_width() != input.get_width();
    const uint2 along(uint(across), uint(!across));
    const uint axis = along.y;
    const uint pixels = texture_extent(input)[axis];
    const uint cells = texture_extent(output)[axis];
    const uint low = position[axis] * pixels;
    const uint high = low + pixels;
    const uint first = low / cells;
    const uint2 start = position * along.yx + first * along;
    const float4 sum = fold(Steps<grid_longest_side>((high - 1U) / cells + 1U - first), float4(0.0F), [&](const uint index, const float4 held) {
        const uint at = (first + index) * cells;
        const uint overlap = metal::min(at + cells, high) - metal::max(at, low);
        return metal::fma(mean_color(input.read(start + index * along)), float4(float(overlap)), held);
    });
    output.write(sum / float(pixels), position);
}

[[kernel]] void mosaic_cells(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    metal::texture2d<float, metal::access::read> grout [[texture(3)]],
    constant Mosaic_finish& finish [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 source = input.read(position);
    const auto tiled = [&] {
        const uint2 size = texture_extent(means);
        const float2 period = float2(texture_extent(output)) / float2(size);
        const float2 point = shading::sample_position(position) / period;
        const uint2 cell = metal::min(uint2(point), size - 1U);
        return tiled_color(source, means.read(cell), [&] { return grout.read(uint2(0U)); }, cell_seam(metal::fract(point) - 0.5F, period), finish);
    };
    output.write(source.a == 0.0F ? source : tiled(), position);
}

[[kernel]] void mosaic_site_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> reference [[texture(1)]],
    metal::texture2d<float, metal::access::read> fine [[texture(2)]],
    constant Mosaic_sites& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(reference));
    const float2 fine_size = float2(texture_extent(fine));
    const metal_voronoi_parameters voronoi = parameters.cells.voronoi;
    const Mosaic_frame frame{parameters.pitch / pixels};
    const int2 cell = frame.origin(texture_extent(output)) + int2(position);
    const Cells<Minkowski_norm> cells{{voronoi.exponent}, voronoi.randomness, 0.0F};
    const auto found = [&, field = seeded(parameters.seed)](const float2 at) __attribute__((always_inline)) { return cells(placed(at).branched(field).branched(0U)); };
    const float2 middle = float2(cell) + 0.5F;
    const float2 site = middle + found(middle).site(int2(0)).from;
    const float reach = voronoi.randomness == 0.0F ? 0.5F : 0.5F * (1.0F + voronoi.randomness) * metal::exp2(1.0F / voronoi.exponent);
    const float2 low = metal::max(frame.uv(site - reach), 0.0F);
    const float2 high = metal::min(frame.uv(site + reach), 1.0F);
    constexpr uint most_samples = 10U;
    const uint2 samples = uint2(metal::clamp(metal::ceil((high - low) * fine_size), 1.0F, float(most_samples)));
    const float2 step = (high - low) / float2(samples);
    const auto read_fine = [&](const float2 uv) __attribute__((always_inline)) {
        constexpr auto wrap = metal_wrap_mode_code_clamp;
        return bilinear(fine, metal::saturate(uv) * fine_size, wrap, wrap, float2(0.0F), [](const float4 value) { return mean_color(value); });
    };
    const auto sample = [&](const uint index, const metal::float2x4 held) {
        const uint2 tap(index % samples.x, index / samples.x);
        const float2 uv = metal::fma(float2(tap) + 0.5F, step, low);
        const auto owner = [&] { return found((uv - 0.5F) / frame.scale).first.cell; };
        const bool inside = voronoi.randomness == 0.0F || metal::all(owner() == cell);
        return inside ? metal::float2x4(held[0] + read_fine(uv), held[1] + 1.0F) : held;
    };
    const uint taps = metal::all(high > low) ? samples.x * samples.y : 0U;
    const auto mean = fold(Steps<most_samples * most_samples>(taps), metal::float2x4(0.0F), sample);
    output.write(mean[1].x > 0.0F ? mean[0] / mean[1].x : read_fine(frame.uv(site)), position);
}

[[kernel]] void mosaic_sites(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> means [[texture(2)]],
    metal::texture2d<float, metal::access::read> grout [[texture(3)]],
    constant Mosaic_sites& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixels = float2(texture_extent(output));
    const float pixel = 1.0F / parameters.pitch;
    const float2 point = pixel_offset(position, pixels) * pixel;
    const uint field = seeded(parameters.seed);
    const metal_noise_source_parameters cells = parameters.cells;
    const float reach = mosaic_finish_reach(parameters.finish);
    const float4 source = input.read(position);
    const float2 slots = float2(texture_extent(means));
    const auto color_at = [&](const auto image, const float2 site) {
        constexpr auto clamp = metal_wrap_mode_code_clamp;
        return bilinear(image, (site * parameters.pitch / pixels + 0.5F) * float2(texture_extent(image)), clamp, clamp);
    };
    const auto tile = [&](const float4 mean, const float3 edge) { return tiled_color(source, mean, [&] { return grout.read(uint2(0U)); }, edge, parameters.finish); };
    const float3 interior(INFINITY, 0.0F, 0.0F);
    const auto cellular = [&] {
        const auto voronoi = cells.voronoi;
        const bool plain = cells.dimensions == 2 && cells.octaves.detail == 0.0F && cells.distortion == 0.0F && voronoi.smoothness == 0.0F && voronoi.feature == metal_voronoi_feature_code_f1;
        const bool euclidean = voronoi.feature == metal_voronoi_feature_code_distance_to_edge || voronoi.feature == metal_voronoi_feature_code_n_sphere_radius;
        const Mosaic_frame frame{parameters.pitch / pixels};
        const metal::float2x2 step(pixel);

        struct Tile {
            int2 cell;
            float2 site;
            float3 edge;
        };

        const Tile hit = placed(float4(point, 0.0F, 0.0F), cells.dimensions, step, [&](const auto place) __attribute__((always_inline)) {
            const auto stray = gradient_noise(branch(field, 0U)).vector(cells.distortion);
            const auto strayed = cells.distortion != 0.0F ? place.moved(place.at + stray(place)) : place;
            const auto at = strayed.branched(field);
            const auto found = Cells<Minkowski_norm>{{euclidean ? 2.0F : voronoi.exponent}, voronoi.randomness, 0.0F}(at.branched(0U));
            const auto border = [&] {
                const auto wall = found.lifted(found.nearest_wall().gap);
                const float2 gradient = float2(wall.slope[0], wall.slope[1]) * pixel;
                const float slope = metal::length(gradient);
                return slope > 0.0F ? float3(wall.value, -gradient) / slope : interior;
            };
            const auto site = [&] { return voronoi_site(at, voronoi, cells.octaves).xy; };
            const auto local = at.at.value() + found.first.from;
            return Tile{int2(found.first.cell[0], found.first.cell[1]), plain ? float2(local[0], local[1]) : site(), reach > 0.0F ? border() : interior};
        });
        const auto assigned = [&] {
            const uint2 size = texture_extent(means);
            const uint2 slot = uint2(hit.cell - frame.origin(size));
            return metal::all(slot < size) ? means.read(slot) : color_at(input, hit.site);
        };
        return tile(plain && parameters.pitch >= 1.0F ? assigned() : color_at(means, hit.site), hit.edge);
    };
    const auto regular = [&] {
        const float2 period = pixels / slots;
        return tile(color_at(means, point), reach > 0.0F ? cell_seam(metal::fract(shading::sample_position(position) / period) - 0.5F, period) : interior);
    };
    output.write(source.a == 0.0F ? source : cells.basis == metal_noise_basis_code_voronoi ? cellular() : regular(), position);
}

// --- [ARRANGEMENTS]

[[kernel]] void imaging_mosaic_lattice(
    metal::texture2d<uint, metal::access::write> pieces [[texture(0)]], metal::texture2d<float, metal::access::write> edges [[texture(1)]], constant imaging_mosaic_laying& record [[buffer(0)]]) {
    struct Cell {
        int2 at;
        Cut cut;
    };

    const uint2 position = grid_position();
    const uint2 count(record.columns, record.rows);
    const float2 rate = float2(count) / float2(record.extent);
    const float2 point = laid_point(record, position) * rate;
    const imaging_mosaic_cuts cuts = record.cuts;
    const auto regular = [&] {
        const float2 local = metal::fract(point) - 0.5F;
        const float2 left = (0.5F - metal::abs(local)) / rate;
        const float2 inward = -metal::copysign(float2(1.0F), local);
        return Cell{int2(metal::floor(point)), left.x < left.y ? Cut{left.x, float2(inward.x, 0.0F)} : Cut{left.y, float2(0.0F, inward.y)}};
    };
    const auto scattered = [&] {
        const uint field = seeded(cuts.seed);
        const auto place = placed(point, metal::float2x2(float2(rate.x, 0.0F), float2(0.0F, rate.y)));
        const auto stray = gradient_noise(branch(field, 0U)).vector(cuts.wander);
        const auto at = (cuts.wander > 0.0F ? place.moved(place.at + stray(place)) : place).branched(field);
        const auto found = Cells<Minkowski_norm>{{cuts.exponent}, cuts.scatter, 0.0F}(at);
        const auto wall = found.lifted(found.nearest_wall().gap);
        const float2 climb = wall.slope * rate;
        const float steepness = metal::length(climb);
        return Cell{found.first.cell, steepness > 0.0F ? Cut{wall.value / steepness, climb / steepness} : Cut{0.0F, float2(0.0F)}};
    };
    const Cell cell = cuts.scatter > 0.0F || cuts.wander > 0.0F ? scattered() : regular();
    const uint2 table = count + 2U * uint(imaging_mosaic_margin);
    const uint2 slot = uint2(cell.at + int(imaging_mosaic_margin));
    const float2 side = 1.0F / rate;
    const uint number = metal::all(slot < table) ? 1U + slot.y * table.x + slot.x : 0U;
    Mosaic_piece{number, cell.cut.distance, Mosaic_piece::visibility(metal::min(side.x, side.y)) * cell.cut.slope, 0.0F}.write(pieces, edges, position);
}

[[kernel]] void imaging_mosaic_rows(metal::texture2d<uint, metal::access::write> sites [[texture(0)]],
    metal::texture2d<float, metal::access::read> stripes [[texture(1)]],
    metal::texture2d<float, metal::access::read> waves [[texture(2)]],
    constant imaging_mosaic_laying& record [[buffer(0)]]) {
    struct Claim {
        float2 place;
        float2 across;
        float along;
        float rank;
    };

    constexpr uint window = 5U;
    constexpr float overlap = 0.25F;
    const Tessera_field field(texture_extent(sites), record);
    const int2 position = int2(grid_position());
    const auto claimed = [&](const int2 cell) {
        const auto found = [&] {
            const float4 held = waves.read(uint2(cell));
            const Stripe_wave wave = Stripe_wave::of(held, record.stagger);
            const float2 phases = stripes.read(uint2(cell)).xy;
            const float2 away = metal::rint(phases) - phases;
            const float2 offset = safe_div(away.x * float2(wave.along.y, -wave.along.x) + away.y * float2(-wave.across.y, wave.across.x), float2(wedge(wave.across, wave.along)), float2(INFINITY));
            const float outside = 0.5F * safe_div(1.0F, metal::length(wave.across));
            const float2 least = -0.5F - metal::select(float2(overlap), float2(outside), cell == 0);
            const float2 most = 0.5F + metal::select(float2(overlap), float2(outside), cell == field.texels - 1);
            const bool owns = held.z > 0.0F && metal::all(offset >= least && offset <= most);
            return Claim{float2(cell) + 0.5F + offset, held.xy, held.z, owns ? metal::max(metal::abs(offset.x), metal::abs(offset.y)) : INFINITY};
        };
        return field.holds(cell) ? found() : Claim{float2(0.0F), float2(0.0F), 0.0F, INFINITY};
    };
    const Claim own = claimed(position);
    const float room = 0.5F * safe_div(1.0F, metal::max(metal::length(own.across), own.along));
    const auto alone = [&] {
        return fold(
            Steps<window * window>(),
            true,
            [&](const uint index, const bool) {
                const Claim other = claimed(position + int2(uint2(index % window, index / window)) - int(window / 2U));
                const bool earlier = other.rank < own.rank || (other.rank == own.rank && index < window * window / 2U);
                return !(earlier && metal::distance(other.place, own.place) < room);
            },
            [](const bool held) { return held; });
    };
    const auto laid = [&] {
        const float2 across = own.across / field.scale;
        const float2 course = metal::normalize(float2(own.across.y, -own.across.x));
        const float2 half_extent = 0.5F * float2(metal::length(course * field.scale) / own.along, 1.0F / metal::length(across));
        return field.stored({own.place * field.scale, half_extent, metal::normalize(float2(across.y, -across.x))});
    };
    sites.write(own.rank < INFINITY && alone() ? laid() : uint4(0U), uint2(position));
}

[[kernel]] void imaging_mosaic_settled(metal::texture2d<uint, metal::access::write> settled [[texture(0)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(1)]],
    metal::texture2d<float> form [[texture(2)]],
    const device imaging_mosaic_sum* sums [[buffer(0)]],
    constant imaging_mosaic_laying& record [[buffer(1)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr float trusted = 0.05F;
    const uint2 position = grid_position();
    const Tessera_field field(texture_extent(settled), record);
    const float4 room = summed(sums[field.number(int2(position)) - 1U]);
    const float2 center = field.scale * safe_div(room.xy, float2(room.z));
    const bool started = !metal::is_null_texture(sites);
    const auto pointed = [&] { return Tessera{center, room.z > 0.0F ? float2(record.half_extent) : float2(0.0F), float2(1.0F, 0.0F)}; };
    const Tessera own = started ? field.read(sites, position) : pointed();
    const auto moved = [&] {
        const float2 home = field.middle(int2(position));
        const float2 drift = metal::max(1.5F * field.scale, 0.5F * metal::min(own.half_extent.x, own.half_extent.y));
        const float2 middle = metal::clamp(metal::mix(own.middle, center, record.fitting.settled), home - drift, home + drift);
        const float growth = metal::sqrt(room.w * field.scale.x * field.scale.y / (4.0F * own.half_extent.x * own.half_extent.y));
        return Tessera{middle, metal::mix(1.0F, growth, record.fitting.fitted) * own.half_extent, own.along};
    };
    const bool inside = own.laid() && metal::all(own.middle >= 0.0F && own.middle <= field.extent);
    const Tessera stood = started && inside && room.z > 0.0F ? moved() : own;
    const Orientation course = metal::is_null_texture(form) || !inside ? Orientation{own.along, 0.0F} : Orientation::of(form.sample(linear, stood.middle / field.extent).xyz);
    settled.write(field.stored({stood.middle, stood.half_extent, course.coherence > trusted ? course.along : own.along}), position);
}

[[kernel]] void imaging_mosaic_owners(metal::texture2d<uint, metal::access::write> owners [[texture(0)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(1)]],
    metal::texture2d<uint, metal::access::read> found [[texture(2)]],
    metal::texture2d<float, metal::access::read> contours [[texture(3)]],
    constant imaging_mosaic_laying& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Tessera_field field(texture_extent(sites), record);
    const auto owner = [&](const int2 at) {
        const auto own = [&] { return sites.read(uint2(at)).z != 0U ? field.number(at) : 0U; };
        return metal::is_null_texture(found) ? own() : found.read(uint2(at)).x;
    };
    owners.write(uint4(field.nearest(sites, Contours::over(contours, field.extent), field.middle(int2(position)), int(record.stride), owner)), position);
}

[[kernel]] void imaging_mosaic_tesserae(metal::texture2d<uint, metal::access::write> pieces [[texture(0)]],
    metal::texture2d<float, metal::access::write> edges [[texture(1)]],
    metal::texture2d<uint, metal::access::read> sites [[texture(2)]],
    metal::texture2d<uint, metal::access::read> owners [[texture(3)]],
    metal::texture2d<float, metal::access::read> lines [[texture(4)]],
    constant imaging_mosaic_laying& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Tessera_field field(texture_extent(sites), record);
    const Contours contours = Contours::over(lines, field.extent);
    const float2 point = laid_point(record, position);
    const uint nearest = field.nearest(sites, contours, point, 1, [&](const int2 at) { return owners.read(uint2(at)).x; });
    const auto cut = [&] {
        constexpr uint sides = 4U;
        constexpr uint taps = 4U;
        constexpr float beyond = 1.4F;
        const Tessera own = field.read(sites, nearest);
        const float2 from = point - own.middle;
        const Cut walls = fold(Steps<sides * taps>(), contours.cut(point), [&](const uint index, const Cut held) {
            const uint side = index / taps;
            const float place = 0.8F * float(index % taps) - 1.2F;
            const float out = (side & 1U) != 0U ? beyond : -beyond;
            const float2 tap = own.middle + own.turned((side < 2U ? float2(out, place) : float2(place, out)) * own.half_extent);
            const uint number = clamped(owners, field.cell(tap)).x;
            const auto met = [&] {
                const Tessera other = field.read(sites, number);
                const float2 toward = other.middle - own.middle;
                const float ahead = own.apart(toward);
                const float behind = other.apart(toward);
                const float2 normal = safe_normalize(own.side_facing(toward) - other.side_facing(-toward));
                const Cut wall{metal::max(metal::dot(normal, behind / (ahead + behind) * toward - from), 0.0F), -normal};
                return wall.distance < held.distance && !contours.part(own.middle, other.middle) ? wall : held;
            };
            return number != 0U && number != nearest ? met() : held;
        });
        const float2 local = own.framed(from);
        const float2 left = (1.0F + record.fitting.slack) * own.half_extent - metal::abs(local);
        const float2 inward = -metal::copysign(float2(1.0F), local);
        const Cut kept = walls.nearer(left.x < left.y ? Cut{left.x, own.turned(float2(inward.x, 0.0F))} : Cut{left.y, own.turned(float2(0.0F, inward.y))});
        const float seen = Mosaic_piece::visibility(2.0F * metal::min(own.half_extent.x, own.half_extent.y));
        return Mosaic_piece{nearest, kept.distance, seen * kept.slope, 2.0F * metal::max(-kept.distance, 0.0F)};
    };
    (nearest != 0U ? cut() : Mosaic_piece{}).write(pieces, edges, position);
}

// --- [CONTOURS]

[[kernel]] void imaging_mosaic_outlines(metal::texture2d<float, metal::access::write> outlines [[texture(0)]],
    metal::texture2d<float, metal::access::read> drawn [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    constant imaging_mosaic_laying& record [[buffer(0)]]) {
    constexpr float step_of_slope = 0.934F;
    constexpr float reach = 0.75F;
    const uint2 position = grid_position();
    const auto found = [&] {
        const float2 rate = float2(texture_extent(picture)) / float2(texture_extent(outlines));
        const auto changed = [&](const float2 place) {
            const Texture_slopes held = texture_slopes(picture, rate * place, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
            const float3 lightening = metal::powr(metal::max(held.value.rgb, 0x1p-10F), -2.0F / 3.0F) / 3.0F;
            return metal::float2x3(lightening * held.slope[0].rgb, lightening * held.slope[1].rgb);
        };
        const float2 place = shading::sample_position(position);
        const metal::float2x3 own = changed(place);
        const float2 along = Orientation::of(structure_tensor(own[0], own[1])).along;
        const float2 across(-along.y, along.x);
        const float apart = metal::max(0.5F / rate.x, 1.0F);
        const auto climb = [&](const metal::float2x3 change) { return metal::length(change * across); };
        const float3 climbs(climb(changed(place - apart * across)), climb(own), climb(changed(place + apart * across)));
        const float bend = climbs.x - 2.0F * climbs.y + climbs.z;
        const float peak = bend < 0.0F ? 0.5F * apart * (climbs.x - climbs.z) / bend : INFINITY;
        return step_of_slope * climbs.y >= record.contrast && metal::abs(peak) <= reach ? float4(1.0F, 1.0F, (2.0F + peak) * across) : float4(0.0F);
    };
    outlines.write(metal::is_null_texture(drawn) ? found() : float4(drawn.read(position).xy, 0.0F, 0.0F), position);
}

[[kernel]] void imaging_mosaic_contours(metal::texture2d<float, metal::access::write> contours [[texture(0)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(1)]],
    const device packed_ushort2* storage [[buffer(0)]],
    constant imaging_distance_transform& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Nearest_sites nearest{storage, texture_extent(outlines), settings};
    const float2 place = shading::sample_position(position);
    const int2 near = nearest(position, 0U);
    const int2 far = nearest(position, 1U);
    const auto middle = [](const int2 site) { return float2(site) + 0.5F; };
    const bool beyond = near.x < 0 || (far.x >= 0 && metal::distance_squared(place, middle(far)) > metal::distance_squared(place, middle(near)));
    const int2 site = beyond ? far : near;
    const auto lined = [&] {
        const float2 found = outlines.read(uint2(site)).zw;
        const float2 way = safe_normalize(place - middle(site));
        const auto sided = [&] { return float4(middle(site) + (metal::all(near == far) ? 0.0F : 0.5F) * way, metal::any(way != 0.0F) ? way : float2(1.0F, 0.0F)); };
        const auto peaked = [&] { return float4(middle(site) + (metal::length(found) - 2.0F) * metal::normalize(found), metal::normalize(found)); };
        return metal::any(found != 0.0F) ? peaked() : sided();
    };
    contours.write(site.x >= 0 ? lined() : float4(0.0F), position);
}

// --- [DRAWINGS]

[[kernel]] void imaging_mosaic_borders(
    metal::texture2d<float, metal::access::write> mask [[texture(0)]], metal::texture2d<uint, metal::access::read> numbers [[texture(1)]], constant imaging_mosaic_laying& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(numbers));
    const uint own = numbers.read(position).x;
    const auto continued = [](const metal_wrap_mode_code wrap) { return wrap == metal_wrap_mode_code_periodic ? wrap : metal_wrap_mode_code_clamp; };
    const auto meets = [&](const int2 step) {
        const int2 at = int2(position) + step;
        const uint other = numbers.read(uint2(int2(wrapped_index(continued(record.leading.across), at.x, extent.x), wrapped_index(continued(record.leading.down), at.y, extent.y)))).x;
        return other != 0U && other != own;
    };
    const bool marked = own == 0U || meets(int2(-1, 0)) || meets(int2(1, 0)) || meets(int2(0, -1)) || meets(int2(0, 1));
    mask.write(float4(float(marked)), position);
}

[[kernel]] void imaging_mosaic_drawing(metal::texture2d<uint, metal::access::write> pieces [[texture(0)]],
    metal::texture2d<float, metal::access::write> edges [[texture(1)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(2)]],
    metal::texture2d<float, metal::access::read> sites [[texture(3)]],
    metal::texture2d<float, metal::access::read> field [[texture(4)]],
    constant imaging_mosaic_laying& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int4 nearest = labeled_sites(sites.read(position));
    const float3 held = field.read(position).xyz;
    const auto numbered = [&](const int2 site) { return site.x >= 0 ? numbers.read(uint2(site)).x : 0U; };
    const uint own = numbers.read(position).x;
    const bool touching = numbered(nearest.xy) != 0U;
    Mosaic_piece{own != 0U ? own : numbered(nearest.zw), touching ? held.x + 1.0F : held.x, held.yz, touching ? 0.0F : record.leading.line * metal::min(record.extent.x, record.extent.y)}.write(
        pieces, edges, position);
}

// --- [COLORS]

[[kernel]] void imaging_mosaic_sums(metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    metal::texture2d<uint, metal::access::read> pieces [[texture(1)]],
    device imaging_mosaic_sum* sums [[buffer(0)]],
    constant imaging_mosaic_laying& record [[buffer(1)]]) {
    struct Run {
        uint number;
        long4 total;
    };

    struct Counted {
        uint number;
        float4 value;
    };

    constexpr float unit = 0x1p18F;
    constexpr float brightest = HALF_MAX;
    const uint2 at = grid_position();
    const uint first = at.x * uint(imaging_mosaic_strip);
    const auto counted = [&](const uint2 pixel) -> Counted {
        const auto pointed = [&] {
            const Tessera_field field(uint2(record.columns, record.rows), record);
            const float2 point = picture.read(pixel).xy;
            const bool stands = present(point) && metal::all(point >= 0.0F && point < field.extent);
            return Counted{stands ? field.number(metal::min(field.cell(point), field.texels - 1)) : 0U, float4(point / field.scale, 1.0F, 1.0F)};
        };
        switch (imaging_mosaic_summed(mosaic_summed)) {
        case imaging_mosaic_summed_light:
            return {pieces.read(pixel).x, picture.read(pixel)};
        case imaging_mosaic_summed_places:
            return {pieces.read(pixel).x, float4(shading::sample_position(pixel), 1.0F, 1.0F)};
        case imaging_mosaic_summed_points:
            return pointed();
        }
    };
    const auto closed = [&](const Run run) {
        return run.number != 0U ? each(Steps<uint(imaging_mosaic_lanes)>(), [&](const uint lane) { return add_wide(sums[run.number - 1U].lanes[lane], run.total[lane]); }) : 0U;
    };
    const uint width = mosaic_summed == imaging_mosaic_summed_places ? pieces.get_width() : picture.get_width();
    const Run last = fold(Steps<uint(imaging_mosaic_strip)>(metal::subsat(width, first)), Run{0U, long4(0)}, [&](const uint step, const Run run) {
        const Counted next = counted(uint2(first + step, at.y));
        const long4 value = present(next.value) ? long4(metal::rint(metal::clamp(next.value, -brightest, brightest) * unit)) : long4(0);
        return next.number == run.number ? Run{next.number, run.total + value} : (closed(run), Run{next.number, value});
    });
    closed(last);
}

[[kernel]] void imaging_mosaic_colors(metal::texture2d<float, metal::access::write> colors [[texture(0)]],
    metal::texture2d<float, metal::access::read> glasses [[texture(1)]],
    const device imaging_mosaic_sum* sums [[buffer(0)]],
    constant imaging_mosaic_setting& setting [[buffer(1)]]) {
    struct Match {
        float missed;
        float share;
        uint glass;
    };

    const uint2 position = grid_position();
    const uint piece = position.y * colors.get_width() + position.x;
    const float4 light = summed(sums[piece]);
    const float3 mean = light.rgb / light.a;
    const auto on_hand = [&] {
        const Steps<grid_longest_side> hand(table_size(glasses));
        const float3 seen = rgb_to_oklab(mean);
        const auto matched = [&](const float mingling, const float3 held) {
            return fold(hand, Match{INFINITY, 0.0F, 0U}, [&](const uint index, const Match best) {
                const float3 glass = table_entry(glasses, index).rgb;
                const float3 way = glass - held;
                const float share = mingling * metal::saturate(safe_div(metal::dot(mean - held, way), metal::dot(way, way)));
                const float missed = metal::distance_squared(seen, rgb_to_oklab(mingling > 0.0F ? held + share * way : glass));
                return missed < best.missed ? Match{missed, share, index} : best;
            });
        };
        const float4 nearest = table_entry(glasses, matched(0.0F, float3(0.0F)).glass);
        const Match beside = matched(1.0F, nearest.rgb);
        return unit_draws(piece, setting.seed).x < setting.mingling * beside.share ? table_entry(glasses, beside.glass) : nearest;
    };
    colors.write(light.a > 0.0F ? (metal::is_null_texture(glasses) ? float4(mean, setting.metal) : on_hand()) : float4(0.0F), position);
}

// --- [SETTING]

[[kernel]] void imaging_mosaic(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<uint, metal::access::read> pieces [[texture(2)]],
    metal::texture2d<float, metal::access::read> edges [[texture(3)]],
    metal::texture2d<float, metal::access::read> colors [[texture(4)]],
    constant imaging_mosaic_setting& settings [[buffer(0)]],
    constant imaging_mosaic_laying& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float4 source = picture.read(position);
    const Mosaic_piece piece = Mosaic_piece::read(pieces, edges, position);
    const auto set = [&] {
        const imaging_mosaic_setting setting = settings;
        const float4 grout = setting.grout;
        const float4 color = table_entry(colors, piece.number - 1U);
        const imaging_mosaic_face held = set_face(setting, color.a);
        const float2 place = place_in(record, position);
        const Mosaic_relief relief = set_relief(piece, setting, held, metal::min(record.extent.x, record.extent.y), place);
        const Placed_lamp lit = Placed_lamp::over(setting, place);
        const auto face = [&] { return lit(metal::exp2(relief.light) * color.rgb, relief.face, held.roughness, color.a); };
        const auto bed = [&] { return lit(metal::mix(color.rgb, grout.rgb, grout.a), relief.bed, setting.joint_roughness, setting.joint_metal); };
        return associated(float4(relief.mortar <= 0.0F ? face() : relief.mortar >= 1.0F ? bed() : metal::mix(face(), bed(), relief.mortar), source.a));
    };
    output.write(source.a > 0.0F && piece.number != 0U ? set() : source, position);
}

[[kernel]] void imaging_mosaic_surface(metal::texture2d<float, metal::access::write> surface [[texture(0)]],
    metal::texture2d<uint, metal::access::read> pieces [[texture(1)]],
    metal::texture2d<float, metal::access::read> edges [[texture(2)]],
    metal::texture2d<float, metal::access::read> colors [[texture(3)]],
    constant imaging_mosaic_setting& settings [[buffer(0)]],
    constant imaging_mosaic_laying& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Mosaic_piece piece = Mosaic_piece::read(pieces, edges, position);
    const auto set = [&] {
        const imaging_mosaic_setting setting = settings;
        const imaging_mosaic_face held = set_face(setting, table_entry(colors, piece.number - 1U).a);
        const Mosaic_relief relief = set_relief(piece, setting, held, metal::min(record.extent.x, record.extent.y), place_in(record, position));
        return float4(relief.height, metal::mix(relief.face, relief.bed, relief.mortar), 1.0F - relief.mortar);
    };
    surface.write(piece.number != 0U ? set() : float4(0.0F), position);
}
