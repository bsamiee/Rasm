#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shading_texture_wrap : uint32_t {
    shading_texture_wrap_transparent_black MEANING("Nothing lies past an edge"),
    shading_texture_wrap_clamp MEANING("The pixels of an edge go on past it"),
    shading_texture_wrap_periodic MEANING("The picture starts again past an edge, as a tile does"),
    shading_texture_wrap_mirror MEANING("The picture turns back at an edge, as in a mirror")
} shading_texture_wrap;

typedef enum __attribute__((enum_extensibility(closed))) shading_texture_filter : uint32_t {
    shading_texture_filter_nearest MEANING("The pixel a place falls in, whose value stays whole"),
    shading_texture_filter_linear MEANING("The two pixels nearest a place along each axis, by how near they lie"),
    shading_texture_filter_cubic MEANING("A curve through four pixels along each axis, which keeps edges sharper"),
    shading_texture_filter_lanczos MEANING("A windowed sinc, the sharpest, which can ring beside a hard edge")
} shading_texture_filter;

typedef enum __attribute__((enum_extensibility(closed))) shading_sampling_limit : uint32_t { shading_sampling_limit_reach = 8U } shading_sampling_limit;

typedef enum __attribute__((enum_extensibility(closed))) shading_picture_fit : uint32_t {
    shading_picture_fit_stretched MEANING("The whole picture, drawn out to the shape"),
    shading_picture_fit_contained MEANING("The whole picture in its own proportions, with room left beside it"),
    shading_picture_fit_covering MEANING("The shape filled in the proportions of the picture, whose sides are cut")
} shading_picture_fit;

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef enum __attribute__((enum_extensibility(closed))) shading_texture_scalar : uint32_t {
    shading_texture_scalar_float32,
    shading_texture_scalar_float16,
    shading_texture_scalar_uint32,
    shading_texture_scalar_int32,
    shading_texture_scalar_uint16,
    shading_texture_scalar_int16,
    shading_texture_scalar_uint8,
    shading_texture_scalar_int8,
    shading_texture_scalar_unorm16 MEANING("A share from 0 to 1, held as a whole number from 0 to 65,535"),
    shading_texture_scalar_unorm8 MEANING("A share from 0 to 1, held as a whole number from 0 to 255")
} shading_texture_scalar;

typedef struct shading_texture_memory {
    void* first MEANING("First texel, aligned to its scalar. A library working without a GPU takes this record wherever an operation takes a texture. It copies the record and leaves the texels where "
                        "they are, so "
                        "the caller keeps them in place, and those of a picture unchanged, for as long as it would keep a texture");
    uint64_t row MEANING("Bytes from one row to the next, 0 where nothing lies between them");
    uint64_t slice MEANING("Bytes from one slice to the next, 0 where nothing lies between them");
    uint32_t width;
    uint32_t height;
    uint32_t depth MEANING("Slices of a volume, 0 for a flat picture");
    uint32_t pictures MEANING("Slices of an array, 0 for one picture");
    uint32_t lanes MEANING("Numbers of one texel, 1 to 4. A lane past them reads as 0, and the fourth as 1");
    shading_texture_scalar scalar;
} shading_texture_memory;

static_assert(sizeof(shading_texture_memory) == 48U && alignof(shading_texture_memory) == 8U);

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Shares of a picture that a shape so large spans across and down, 1 where it spans just the whole") static inline packed_float2 shading_picture_fitted_scale(
    const shading_picture_fit fit, const packed_float2 extent, const packed_float2 size) {
    const packed_float2 widths = {extent.x / size.x, extent.y / size.y};
    const float least = widths.x < widths.y ? widths.x : widths.y;
    const float most = widths.x < widths.y ? widths.y : widths.x;
    const float held = fit == shading_picture_fit_contained ? least : most;
    const packed_float2 whole = {1.0F, 1.0F};
    const packed_float2 scale = {widths.x / held, widths.y / held};
    return fit == shading_picture_fit_stretched ? whole : scale;
}

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler edge_texels(metal::coord::pixel, metal::address::clamp_to_edge);
constexpr constant metal::sampler edge_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler unit_nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
constexpr constant metal::sampler unit_linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler zero_linear(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
constexpr constant metal::sampler tile_linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
constexpr constant metal::sampler panorama_linear(metal::coord::normalized, metal::s_address::repeat, metal::t_address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler edge_trilinear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
constexpr constant float2 catmull_rom_bend(0.0F, 0.5F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Sample_identity {
    auto operator()(const float4 stored) const -> float4 { return stored; }
};

template <typename Read>
struct Sample_grid {
    uint2 extent;
    Read read;

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }
};

template <typename Read>
Sample_grid(uint2, Read) -> Sample_grid<Read>;

template <typename Texture>
struct Texture_level {
    Texture texture;
    uint level;

    auto get_width() const -> uint { return texture.get_width(level); }

    auto get_height() const -> uint { return texture.get_height(level); }

    auto read(const uint2 at) const -> float4 { return float4(texture.read(at, level)); }
};

template <typename Texture>
Texture_level(Texture, uint) -> Texture_level<Texture>;

struct Texture_filter {
    shading_texture_filter sampling;
    int reach;
    shading_texture_wrap across;
    shading_texture_wrap down;
    bool associated = false;
    float2 bend MEANING("B and C of a cubic, after Mitchell and Netravali") = float2(0.0F, 0.75F);

    auto wrapped(float2 point, float2 size) const -> float3;
};

struct Cubic_bspline {
    auto operator()(const float share) const -> metal::float3x4 {
        const float2 t(share, 1.0F - share);
        const float2 inner = 4.0F + t * t * (3.0F * t - 6.0F);
        const float2 outer = t * t * t;
        const float2 slope = 0.5F * t * (4.0F - 3.0F * t);
        return metal::float3x4(float4(outer.y, inner, outer.x) / 6.0F, float4(-0.5F * t.y * t.y, -slope.x, slope.y, 0.5F * t.x * t.x), float4(t.y, 3.0F * t - 2.0F, t.x));
    }
};

struct Texture_slopes {
    float4 value;
    metal::float2x4 slope;
    metal::float3x4 curvature;
};

struct Footprint {
    static constexpr constant uint side = 32U;

    float2 pitch;
    float2 low;
    float2 high;
    int2 first;
    uint2 count;

    Footprint(const float2 center, const float2 span)
        : pitch(metal::max(span / float(side - 1U), 1.0F)),
          low((center - 0.5F * span) / pitch),
          high((center + 0.5F * span) / pitch),
          first(int2(metal::floor(low))),
          count(metal::min(uint2(int2(metal::ceil(high)) - first), uint2(side))) {}

    auto share(const int2 cell) const -> float2 { return metal::max(metal::min(high, float2(cell + 1)) - metal::max(low, float2(cell)), 0.0F) / (high - low); }

    auto texel(const int2 cell) const -> int2 { return int2(metal::floor(0.5F * (metal::max(low, float2(cell)) + metal::min(high, float2(cell + 1))) * pitch)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRAPPING]

template <typename T>
static inline auto wrap_period(const shading_texture_wrap wrap, const T size) -> T {
    return size * T(metal::subsat(uint(wrap), uint(shading_texture_wrap_clamp)));
}

template <typename Index>
static inline auto wrapped_index(const shading_texture_wrap wrap, const Index index, const int extent) -> Index {
    const auto inside = index >= 0 && index < extent;
    const int period = wrap_period(wrap, extent);
    const auto cycled = [&] {
        const Index remainder = index % period;
        const Index positive = metal::select(remainder, remainder + period, remainder < 0);
        return wrap == shading_texture_wrap_mirror ? metal::min(positive, period - 1 - positive) : positive;
    };
    return metal::all(inside) ? index
           : period > 0       ? cycled()
                              : metal::select(metal::min(metal::max(index, Index(0)), Index(extent - 1)), Index(-1), wrap == shading_texture_wrap_transparent_black && !inside);
}

static inline auto wrapped_point(const shading_texture_wrap across, const shading_texture_wrap down, const float2 point, const float2 size, const float2 offset = float2(0.0F)) -> float3 {
#pragma METAL fp math_mode(safe)
    const auto along = [&](const shading_texture_wrap wrap, const int axis) {
        const float period = wrap_period(wrap, size[axis]);
        const auto cycled = [&] {
            const float turn = coordinate_remainder(coordinate_remainder(point[axis], period) + coordinate_remainder(offset[axis], period), period);
            const float span = metal::abs(turn);
            return float2(wrap == shading_texture_wrap_mirror ? metal::min(span, period - span) : metal::select(turn, turn + period, turn < 0.0F), 1.0F);
        };
        const float at = point[axis] + offset[axis];
        const float covered = wrap == shading_texture_wrap_transparent_black ? metal::saturate(0.5F + metal::min(at, size[axis] - at)) : 1.0F;
        const bool placed = metal::isfinite(point[axis]) && metal::isfinite(offset[axis]) && size[axis] > 0.0F;
        return !placed ? float2(0.0F) : period > 0.0F ? cycled() : float2(metal::clamp(at, 0.5F, size[axis] - 0.5F), covered);
    };
    const float2 column = along(across, 0);
    const float2 row = along(down, 1);
    return float3(column.x, row.x, column.y * row.y);
}

inline auto Texture_filter::wrapped(const float2 point, const float2 size) const -> float3 {
    const bool nearest = sampling == shading_texture_filter_nearest;
    return wrapped_point(across, down, nearest ? metal::floor(point) : point, size, float2(nearest ? 0.5F : 0.0F));
}

// --- [READS]

template <typename Texture, typename... Level>
static inline auto texture_extent(const Texture texture, const Level... level) -> uint2 {
    return uint2(texture.get_width(level...), texture.get_height(level...));
}

namespace graphics::shading {

static inline auto inside_extent(const float2 pixel, const uint2 size) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(size)); }

}

template <typename Texture, typename Map = Sample_identity>
static inline auto fetched(const Texture& texture, const int2 index, const Map& map = {}) -> float4 {
    return metal::all(index >= 0) ? map(float4(texture.read(uint2(index)))) : float4(0.0F);
}

template <typename Texture, typename Map = Sample_identity>
static inline auto texel(const Texture texture, const int2 index, const shading_texture_wrap across, const shading_texture_wrap down, const Map& map = {}) -> float4 {
    return fetched(texture, int2(wrapped_index(across, index.x, int(texture.get_width())), wrapped_index(down, index.y, int(texture.get_height()))), map);
}

template <typename Texture>
static inline auto read_or(const Texture texture, const uint2 at, const decltype(texture.read(at)) absent) -> decltype(texture.read(at)) {
    return metal::is_null_texture(texture) ? absent : texture.read(at);
}

static inline auto sampled_or(const metal::texture2d<float> texture, const float2 uv, const float4 absent) -> float4 {
    return metal::is_null_texture(texture) ? absent : texture.sample(unit_linear, uv, metal::level(0.0F));
}

static inline auto texel_under(const float2 uv, const uint2 extent) -> uint2 { return metal::min(uint2(metal::saturate(uv) * float2(extent)), metal::subsat(extent, uint2(1U))); }

template <typename Texture, typename Value, typename Place>
static inline auto write_bound(const Texture texture, const Value value, const Place at) -> void {
    metal::is_null_texture(texture) ? void() : texture.write(value, at);
}

template <typename T>
static inline auto clamped(const metal::texture2d<T, metal::access::read> texture, const int2 at, const int2 offset = int2(0)) -> metal::vec<T, 4> {
    return texture.read(edge_texels, at, offset);
}

template <int Columns, int Rows, typename T, metal::access Access>
static inline auto clamped_pair(const metal::texture2d<T, Access> texture, const int2 at, const int2 offset = int2(0)) -> metal::block_color<metal::vec<T, 4>, Columns, Rows> {
    return texture.template block_read<Columns, Rows>(edge_texels, at, offset);
}

template <typename T>
[[gnu::always_inline]] static inline auto clamped_window(const metal::texture2d<T, metal::access::read> texture, const int2 at, const metal::vec<T, 4> center) -> metal::array<metal::vec<T, 4>, 9> {
    const auto [nw, n] = clamped_pair<2, 1>(texture, at, int2(-1, -1));
    const auto [ne, e] = clamped_pair<1, 2>(texture, at, int2(1, -1));
    const auto [s, se] = clamped_pair<2, 1>(texture, at, int2(0, 1));
    const auto [w, sw] = clamped_pair<1, 2>(texture, at, int2(-1, 0));
    return {{nw, n, ne, w, center, e, sw, s, se}};
}

static inline auto sampled_normal(const metal::texture2d<float, metal::access::read> normals, const uint2 at) -> float3 { return safe_normalize(read_or(normals, at, float4(0.0F)).xyz, 1e-6F); }

template <typename... T>
static inline auto same_chart(const uint2 pixel, const metal::texture2d<T, metal::access::read>... charts) {
    const auto matching = [&](const auto map) {
        const bool mapped = !metal::is_null_texture(map);
        const auto label = read_or(map, pixel, decltype(map.read(pixel))(0)).x;
        return [=](const uint2 neighbor) { return !mapped || label == map.read(neighbor).x; };
    };
    return [](const auto... match) { return [=](const uint2 neighbor) { return (... && match(neighbor)); }; }(matching(charts)...);
}

// --- [TABLES]

static inline auto table_size(const shading_texture_table table) -> uint { return table.get_width() * table.get_height(); }

static inline auto table_entry(const shading_texture_table table, const uint index) -> float4 { return table.read(uint2(index % table.get_width(), index / table.get_width())); }

static inline auto table_sample(const metal::texture2d<float> table, const float2 uv) -> float4 {
    const float2 extent = float2(texture_extent(table));
    return table.sample(unit_linear, (metal::saturate(uv) * (extent - 1.0F) + 0.5F) / extent, metal::level(0.0F));
}

template <typename Table>
static inline auto ramp_sample(const Table table, const uint first, const uint count, const float offset, const float position) -> float4 {
    const auto read = [&](const uint at) -> float4 {
        if constexpr (metal::is_pointer_v<Table>) {
            return float4(table[first + at]);
        } else {
            return float4(table.read(uint2(first + at, 0U)));
        }
    };
    const auto interpolated = [&] {
        const float last = float(count - 1U);
        const float span = last + 2.0F * offset;
        const float index = metal::clamp(metal::fma(position, span, -offset), 0.0F, last);
        const float nearest = metal::round(index);
        const uint low = uint(index);
        return nearest == index || position == (nearest + offset) / span ? read(uint(nearest)) : metal::mix(read(low), read(low + 1U), index - float(low));
    };
    return count == 0U ? float4(0.0F) : count == 1U ? read(0U) : interpolated();
}

template <typename Read>
static inline auto tetrahedral(const float3 share, const Read& corner) {
    const float3 rank = float3(share.yzx < share) + float3(share.zxy <= share);
    const float most = metal::max3(share.x, share.y, share.z);
    const float least = metal::min3(share.x, share.y, share.z);
    const float middle = share.x + share.y + share.z - most - least;
    const auto weighted = [&](const float weight, const uint3 at) { return weight > 0.0F ? weight * corner(at) : decltype(corner(uint3(0U)))(0.0F); };
    return weighted(1.0F - most, uint3(0U)) + weighted(most - middle, uint3(rank > 1.5F)) + weighted(middle - least, uint3(rank > 0.5F)) + weighted(least, uint3(1U));
}

// --- [RECONSTRUCTION]

template <typename T>
static inline auto gaussian_weight(const T squared, const float sigma) -> T {
    const float variance = sigma * sigma;
    return variance >= FLT_MIN ? metal::fast::exp2(squared * (-0.5F * M_LOG2E_F / variance)) : metal::select(T(0.0F), T(1.0F), squared == 0.0F);
}

MEANING("Cubic of Mitchell and Netravali so many texels from its middle, six times over. B of 0 passes through every texel, and C of a half then keeps a straight ramp straight") template <typename T>
static inline auto cubic_weight(const T span, const float2 bend) -> T {
    const T tail = metal::max(2.0F - span, T(0.0F));
    const T near = span * span * ((12.0F - 9.0F * bend.x - 6.0F * bend.y) * span - (18.0F - 12.0F * bend.x - 6.0F * bend.y)) + 6.0F - 2.0F * bend.x;
    return metal::select(tail * tail * (bend.x * tail - 6.0F * bend.y * (span - 1.0F)), near, span < 1.0F);
}

template <typename Texture, typename Map = Sample_identity>
static inline auto bilinear(const Texture texture, const float2 point, const shading_texture_wrap across, const shading_texture_wrap down, const float2 offset = float2(0.0F), const Map& map = {})
    -> float4 {
    const int2 size = int2(texture_extent(texture));
    const float3 wrapped = wrapped_point(across, down, point, float2(size), offset);
    const float2 at = wrapped.xy - 0.5F;
    const int2 base = int2(metal::floor(at));
    const float2 share = at - float2(base);
    const int2 columns = wrapped_index(across, base.x + int2(0, 1), size.x);
    const int2 rows = wrapped_index(down, base.y + int2(0, 1), size.y);
    const auto horizontal = [&](const int y) {
        const float4 first = fetched(texture, int2(columns.x, y), map);
        return share.x > 0.0F && columns.x != columns.y ? metal::mix(first, fetched(texture, int2(columns.y, y), map), share.x) : first;
    };
    const auto interpolated = [&] {
        const float4 upper = horizontal(rows.x);
        return share.y > 0.0F && rows.x != rows.y ? metal::mix(upper, horizontal(rows.y), share.y) : upper;
    };
    return wrapped.z > 0.0F ? interpolated() * wrapped.z : float4(0.0F);
}

template <typename Texture, typename Map = Sample_identity>
static inline auto bilinear(const Texture texture, const float2 point, const Map& map = {}) -> float4 {
    return bilinear(texture, point, shading_texture_wrap_clamp, shading_texture_wrap_clamp, float2(0.0F), map);
}

template <typename Map = Sample_identity>
static inline auto bilinear(const metal::texture2d<float, metal::access::read> texture, const float2 point, const Map& map = {}) -> float4 {
    const float2 at = metal::clamp(point, float2(0.5F), float2(texture_extent(texture)) - 0.5F) - 0.5F;
    const float2 base = metal::floor(at);
    const float2 share = at - base;
    const auto blended = [](const float4 first, const float4 second, const float part) { return part > 0.0F ? metal::mix(first, second, part) : first; };
    const auto line = [&](const int row) {
        const auto [left, right] = clamped_pair<2, 1>(texture, int2(base), int2(0, row));
        return blended(map(left), map(right), share.x);
    };
    return present(point) ? blended(line(0), line(1), share.y) : float4(0.0F);
}

template <metal::s_address Across, metal::t_address... Down>
static constexpr auto wrapped_row() -> metal::array<metal::sampler, 4> {
    return {{metal::sampler(metal::coord::normalized, Across, Down, metal::filter::linear, metal::mip_filter::linear)...}};
}

template <metal::s_address... Across>
static constexpr auto wrapped_table() -> metal::array<metal::array<metal::sampler, 4>, 4> {
    return {{wrapped_row<Across, metal::t_address::clamp_to_zero, metal::t_address::clamp_to_edge, metal::t_address::repeat, metal::t_address::mirrored_repeat>()...}};
}

constexpr constant auto wrapped_samplers = wrapped_table<metal::s_address::clamp_to_zero, metal::s_address::clamp_to_edge, metal::s_address::repeat, metal::s_address::mirrored_repeat>();

static_assert(shading_texture_wrap_transparent_black == 0U && shading_texture_wrap_clamp == 1U && shading_texture_wrap_periodic == 2U && shading_texture_wrap_mirror == 3U);

static inline auto trilinear(const metal::texture2d<float, metal::access::sample> texture, const float2 point, const float level, const shading_texture_wrap across, const shading_texture_wrap down)
    -> float4 {
    return texture.sample(wrapped_samplers[across & 3U][down & 3U], point / float2(texture_extent(texture)), metal::level(level));
}

template <typename Tap>
static inline auto cubic_bspline_taps(const Tap& tap, const float2 grid, const bool2 smooth) {
    const auto along = [&](const int axis) {
        const float whole = metal::floor(grid[axis]);
        const float4 weights = Cubic_bspline{}(grid[axis] - whole)[0];
        const float2 sums = weights.xz + weights.yw;
        return smooth[axis] ? float4(whole + float2(-0.5F, 1.5F) + weights.yw / sums, 1.0F - sums.y, sums.y) : float4(float2(grid[axis] + 0.5F), 1.0F, 0.0F);
    };
    const float4 across = along(0);
    const float4 down = along(1);
    const auto row = [&](const float y, const float weight) {
        const auto first = tap(float2(across.x, y), across.z * weight);
        return smooth.x ? first + tap(float2(across.y, y), across.w * weight) : first;
    };
    const auto first = row(down.x, down.z);
    return smooth.y ? first + row(down.y, down.w) : first;
}

static inline auto cubic_bspline(const metal::texture2d<float, metal::access::sample> image, const float2 pixel, const bool2 smooth = bool2(true)) -> float4 {
    const uint2 size = texture_extent(image);
    const float2 grid = metal::select(pixel - 0.5F, float2(0.0F), size == 1U);
    return cubic_bspline_taps([&](const float2 at, const float weight) { return image.sample(edge_linear, at) * weight; }, grid, smooth && size > 1U);
}

static inline auto cubic_bspline_level(const float variance, const float halving = 0.25F) -> float {
    constexpr float spline = 1.0F / 3.0F;
    const float held = halving / 3.0F;
    return 0.5F * metal::log2(metal::max((variance + held) / (spline + held), 1.0F));
}

template <typename Texture, typename Weights = Cubic_bspline>
static inline auto texture_slopes(const Texture& texture, const float2 point, const shading_texture_wrap across, const shading_texture_wrap down, const Weights& weights = {}) -> Texture_slopes {
    const int2 size = int2(texture_extent(texture));
    const float2 grid = point - 0.5F;
    const float2 base = metal::floor(grid);
    const metal::float3x4 x = weights(grid.x - base.x);
    const metal::float3x4 y = weights(grid.y - base.y);
    const auto reached = [](const shading_texture_wrap wrap, const float first, const int extent, const metal::float3x4 held) {
        return metal::select(wrapped_index(wrap, int(first) + int4(-1, 0, 1, 2), extent), int4(-1), held[0] == 0.0F && held[1] == 0.0F);
    };
    const int4 columns = reached(across, base.x, size.x, x);
    const int4 rows = reached(down, base.y, size.y, y);
    const auto line = [&](const int row) {
        const auto tap = [&](const int column) { return fetched(texture, int2(column, row)); };
        return metal::float4x4(tap(columns.x), tap(columns.y), tap(columns.z), tap(columns.w));
    };
    const metal::array<metal::float4x4, 4> taps{{line(rows.x), line(rows.y), line(rows.z), line(rows.w)}};
    const auto blended = [&](const int order_across, const int order_down) {
        const float4 held = x[order_across];
        return metal::float4x4(taps[0] * held, taps[1] * held, taps[2] * held, taps[3] * held) * y[order_down];
    };
    return {blended(0, 0), metal::float2x4(blended(1, 0), blended(0, 1)), metal::float3x4(blended(2, 0), blended(1, 1), blended(0, 2))};
}

template <typename Texture, typename Map = Sample_identity>
static inline auto sampled(const Texture texture, const float2 point, const Texture_filter filter, const Map& map = {}) -> float4 {
    struct Taps {
        int4 texels;
        float4 weights;
    };

    const int2 size = int2(texture_extent(texture));
    const float4 stored = chosen<shading_texture_filter_nearest, shading_texture_filter_linear, shading_texture_filter_cubic, shading_texture_filter_lanczos>(filter.sampling, [&](const auto known) {
        constexpr shading_texture_filter method = decltype(known)::value;
        constexpr int lanes = method <= shading_texture_filter_linear ? int(method) + 1 : 4;
        constexpr uint blocks = method == shading_texture_filter_lanczos ? uint(shading_sampling_limit_reach) / 2U : 1U;
        const int radius = method == shading_texture_filter_lanczos ? metal::clamp(filter.reach, 1, int(shading_sampling_limit_reach)) : int(method);
        const auto weights = [&](const float share, const int4 offset) -> float4 {
#pragma METAL fp math_mode(safe)
            const float4 distance = share - float4(offset);
            const float4 span = metal::abs(distance);
            if constexpr (method == shading_texture_filter_nearest) {
                return float4(offset == 0);
            } else if constexpr (method == shading_texture_filter_linear) {
                return metal::max(1.0F - span, 0.0F);
            } else if constexpr (method == shading_texture_filter_cubic) {
                return cubic_weight(span, filter.bend);
            } else {
                const float4 window = distance / float(radius);
                const float4 lobes = safe_div(float4(share), distance, float4(1.0F)) * float4(1 - 2 * (offset & 1));
                return metal::select(float4(0.0F), lobes * safe_div(metal::precise::sinpi(window), M_PI_F * window, float4(1.0F)), metal::abs(window) < 1.0F);
            }
        };
        const auto taps = [&](const shading_texture_wrap wrap, const float at, const int extent, const uint block) {
            const float period = wrap_period(wrap, float(extent));
            const float pad = float(radius) + 1.0F;
            const float place = period > 0.0F ? coordinate_remainder(at, period) : metal::clamp(at, -pad, float(extent) + pad);
            const float center = metal::floor(place);
            const float share = place - center - 0.5F;
            const int4 offsets = metal::min(int(share >= 0.0F) - radius, 0) + 4 * int(block) + int4(0, 1, 2, 3);
            return Taps{wrapped_index(wrap, int(center) + offsets, extent), weights(share, offsets)};
        };
        const auto weighted = [&](const float4 held, const auto read) {
            return unrolled<0, lanes>(float4(0.0F), [&](const int tap, const float4 sum) { return held[tap] != 0.0F ? sum + held[tap] * read(tap) : sum; });
        };
        const uint side = uint(metal::max(radius + 1, 2)) / 2U;
        const bool readable = present(point) && metal::all(size > 0);
        const auto sum = fold(Steps<blocks * blocks>(readable ? side * side : 0U), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
            const Taps across = taps(filter.across, point.x, size.x, index % side);
            const Taps down = taps(filter.down, point.y, size.y, index / side);
            const auto row = [&](const int y) { return weighted(across.weights, [&](const int tap) { return fetched(texture, int2(across.texels[tap], y), map); }); };
            return held
                   + metal::float2x4(
                       weighted(down.weights, [&](const int tap) { return row(down.texels[tap]); }), float4(metal::dot(across.weights, float4(1.0F)) * metal::dot(down.weights, float4(1.0F))));
        });
        return safe_div(sum[0], sum[1]);
    });
    return filter.associated && filter.sampling >= shading_texture_filter_cubic ? stored * safe_div(metal::saturate(stored.a), stored.a, 1.0F) : stored;
}

static inline auto sampled(const metal::texture2d<float, metal::access::sample> texture, const float2 point, const Texture_filter filter) -> float4 {
    const bool filtered = filter.sampling == shading_texture_filter_linear && present(point);
    return filtered ? trilinear(texture, point, 0.0F, filter.across, filter.down) : sampled(texture, point, filter, Sample_identity{});
}

// --- [FOOTPRINTS]

MEANING("Longest way across what two steps of a pixel span") template <int Columns, int Rows>
static inline auto footprint_width(const metal::matrix<float, Columns, Rows> steps) -> float {
    const float longest = metal::max(metal::length(steps[0]), metal::length(steps[1]));
    const auto right = steps[0] * safe_div(1.0F, longest);
    const auto down = steps[1] * safe_div(1.0F, longest);
    const float2 squared(metal::length_squared(right), metal::length_squared(down));
    return longest * metal::sqrt(0.5F * (squared.x + squared.y + metal::length(float2(squared.x - squared.y, 2.0F * metal::dot(right, down)))));
}

static inline auto footprint_axes(const metal::float2x2 steps) -> float2 {
    const float major = footprint_width(steps);
    return float2(major, safe_div(metal::abs(wedge(steps[0], steps[1])), major));
}

template <typename Texture, typename Map = Sample_identity>
static inline auto anisotropic(const Texture texture, const float2 point, const metal::float2x2 steps, const shading_texture_wrap across, const shading_texture_wrap down, const Map& map = {})
    -> float4 {
    constexpr uint most_taps = 8U;
    constexpr float rounding = 1.0F - 8.0F * FLT_EPSILON;
    const float2 axes = footprint_axes(steps);
    const float finest = metal::max(axes.y, axes.x / float(most_taps));
    const Texture_level image{texture, uint(metal::clamp(metal::log2(finest), 0.0F, float(texture.get_num_mip_levels() - 1U)))};
    const float2 scale = float2(texture_extent(image)) / float2(texture_extent(texture));
    const float2 spans(metal::length(steps[0] * scale), metal::length(steps[1] * scale));
    const uint2 taps = uint2(metal::clamp(metal::ceil(spans * rounding), 1.0F, float(most_taps)));
    return fold(Steps<most_taps * most_taps>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 sum) {
        const float2 offset = (float2(index % taps.x, index / taps.x) + 0.5F) / float2(taps) - 0.5F;
        return sum + bilinear(image, (point + steps * offset) * scale, across, down, float2(0.0F), map);
    }) / float(taps.x * taps.y);
}

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_footprint(const Footprint footprint, const uint2 source, const State& initial, const Step& step) {
    return fold(Steps<Footprint::side * Footprint::side>(footprint.count.x * footprint.count.y), initial, [&](const uint index, const State& held) __attribute__((always_inline)) {
        const int2 cell = footprint.first + int2(uint2(index % footprint.count.x, index / footprint.count.x));
        const float2 share = footprint.share(cell);
        const int2 at = footprint.texel(cell);
        return metal::all(at >= 0 && at < int2(source) && share > 0.0F) ? step(uint2(at), share.x * share.y, held) : held;
    });
}

template <typename Value, typename Pair>
[[gnu::always_inline]] static inline auto area_sum(const float2 center, const float2 footprint, const Value& none, const Pair& pair) {
    const Footprint covered(center, footprint);
    const uint pairs = (covered.count.x + 1U) / 2U;
    return fold(Steps<Footprint::side * Footprint::side / 2U>(pairs * covered.count.y), none, [&](const uint index, const Value& held) __attribute__((always_inline)) {
        const int2 cell = covered.first + int2(int(2U * (index % pairs)), int(index / pairs));
        const float2 share = covered.share(cell);
        const int2 at(int(metal::rint(float(cell.x + 1) * covered.pitch.x)) - 1, covered.texel(cell).y);
        return held + pair(at, share.y * float2(share.x, covered.share(cell + int2(1, 0)).x));
    });
}

template <metal::access Access>
static inline auto area_average(const metal::texture2d<float, Access> image,
    const float2 center,
    const float2 footprint,
    const shading_texture_wrap across = shading_texture_wrap_clamp,
    const shading_texture_wrap down = shading_texture_wrap_clamp) -> float4 {
    const bool edged = across == shading_texture_wrap_clamp && down == shading_texture_wrap_clamp;
    return area_sum(center, footprint, float4(0.0F), [&](const int2 at, const float2 shares) {
        const auto adjacent = [&] {
            const auto [left, right] = clamped_pair<2, 1>(image, at);
            return shares.x * left + shares.y * right;
        };
        const auto wrapped = [&] { return shares.x * texel(image, at, across, down) + shares.y * texel(image, at + int2(1, 0), across, down); };
        return edged ? adjacent() : wrapped();
    });
}

// --- [COVERAGE]

static inline auto coverage_read(const shading_texture_table plane, const float2 uv) -> float { return metal::saturate(bilinear(plane, metal::saturate(uv) * float2(texture_extent(plane))).r); }

#endif
