#pragma once

#ifdef __METAL_VERSION__
#include "cells.h"
#include "gradient_noise.h"
#include "noise.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Voronoi_site {
    float order;
    float4 site;
    int4 cell;
};

struct Voronoi_neighbors {
    Voronoi_site first;
    Voronoi_site second;
};

struct Cell_lattice {
    Lattice_point point;
    int rank;
    float randomness;
    uint field;

    Cell_lattice(const Noise_point sample, const float jitter, const uint seed)
        : point(lattice_split(sample)), rank(sample.rank), randomness(jitter), field(seed) {}

    template <typename Then>
    auto found(const float exponent, const Then then) const {
        return placed(point.origin + point.local, rank, metal::float2x2(0.0F), [&](const auto at) {
            const auto cells = Cells<>{{exponent}, randomness, 0.0F}(at.moved(at.at + 0.5F * (1.0F - randomness)).branched(field));
            return then(cells, [](const auto lanes) { return lanes_of<4, float>([&](const int axis) { return axis < decltype(at)::rank ? lanes[axis] : 0.0F; }); });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto voronoi_ranked(const Cell_lattice lattice, const float exponent) -> Voronoi_neighbors {
    return lattice.found(exponent, [&](const auto cell, const auto wide) {
        const auto seen = [&](const auto site) { return Voronoi_site{site.order, lattice.point.local + wide(site.from), int4(wide(site.cell))}; };
        return Voronoi_neighbors{seen(cell.first), seen(cell.other)};
    });
}

static inline auto voronoi_nearest(const Cell_lattice lattice, const float exponent) -> Voronoi_site { return voronoi_ranked(lattice, exponent).first; }

template <typename Then>
static inline auto cell_ranked(const Noise_point point, const float exponent, const float randomness, const uint field, const Then then) {
    const Cell_lattice lattice{point, randomness, field};
    return lattice.found(exponent, [&](const auto cell, const auto wide) {
        const auto seen = [&](const auto site) { return Noise_sample{cell.away(site).value * metal::powr(float(point.rank), -1.0F / exponent), lattice.point.origin + lattice.point.local + wide(site.from)}; };
        return then(seen(cell.first), seen(cell.other));
    });
}

static inline auto voronoi_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_voronoi_parameters record, const uint field, const metal::float2x2 pixel = metal::float2x2(0.0F)) -> Noise_sample {
    return placed(point.at, point.rank, pixel, [&](const auto at) { return voronoi_sample(at, octaves, record, field); });
}

template <typename Then>
static inline auto at_rank(const Noise_point point, const metal::float2x2 pixel, const Then then) { return placed(point.at, point.rank, pixel, then); }

template <bool Differentiate = false>
static inline auto fractal_sample(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters law, const uint field, const float footprint) -> Gradient_sample {
    return at_rank(point, metal::float2x2(footprint), [&](const auto at) {
        const auto level = gradient_noise(field).octaves(Cascade{octaves, law})(at);
        return Gradient_sample{level.value, lanes_of<4, float>([&](const int axis) { return Differentiate && axis < decltype(at)::rank ? level.slope[axis] : 0.0F; })};
    });
}

static inline auto fractal(const Noise_point point, const metal_octaves_parameters octaves, const metal_perlin_parameters law, const uint field) -> float { return fractal_sample(point, octaves, law, field, 0.0F).value; }

static inline auto fbm(const Noise_point point, const metal_octaves_parameters octaves, const uint field, const float footprint = 0.0F) -> float { return fractal_sample(point, octaves, {}, field, footprint).value; }
#endif
