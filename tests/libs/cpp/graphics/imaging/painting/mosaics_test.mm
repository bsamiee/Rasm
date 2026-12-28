#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <map>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/painting/mosaics.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Laid {
    id<MTLTexture> _Nonnull pieces;
    id<MTLTexture> _Nonnull edges;
};

struct Drawn_piece {
    std::uint32_t number;
    std::array<float, 4> edge;
};

auto blank(const Image& image, NSUInteger width, NSUInteger height, MTLPixelFormat format) -> id<MTLTexture> _Nonnull {
    return checked(image.gpu.texture(MTLSizeMake(width, height, 1U), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
}

auto numbers(const Image& image, NSUInteger width, std::span<const std::uint32_t> values) -> id<MTLTexture> _Nonnull {
    return checked(image.gpu.texture(MTLSizeMake(width, values.size() / width, 1U), MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(values)));
}

auto kernel(std::string entry, id<MTLTexture> into, std::vector<test::metal::Texture_binding> textures, std::vector<test::metal::Buffer_binding> buffers) -> test::metal::Dispatch {
    textures.push_back({.index = 0U, .texture = into});
    return {.entry = std::move(entry), .grid = MTLSizeMake(into.width, into.height, 1U), .buffers = std::move(buffers), .textures = std::move(textures)};
}

auto laid_on(const Image& image, NSUInteger width, NSUInteger height) -> Laid {
    return {.pieces = blank(image, width, height, MTLPixelFormatR32Uint), .edges = blank(image, width, height, MTLPixelFormatRGBA32Float)};
}

auto run(const Image& image, const std::vector<Step>& steps) -> void {
    checked(image.gpu.run(steps).transform([](const auto&) static {}));
}

auto drawn(const Image& image, const Laid& laid) -> std::vector<Drawn_piece> {
    return std::views::zip_transform([](std::uint32_t number, const std::array<float, 4>& edge) static { return Drawn_piece{number, edge}; },
               checked(image.gpu.read_texture<std::uint32_t>(laid.pieces)),
               checked(image.gpu.read_texture<std::array<float, 4>>(laid.edges)))
           | std::ranges::to<std::vector>();
}

auto lattice(const Image& image, const Laid& laid, const imaging_mosaic_grid& grid) -> void {
    run(image, {kernel("imaging_mosaic_lattice", laid.pieces, {{.index = 1U, .texture = laid.edges}}, {{.index = 0U, .buffer = image.uniform(grid)}})});
}

auto colors_of(const Image& image, id<MTLTexture> picture, id<MTLTexture> pieces, NSUInteger width, NSUInteger height) -> id<MTLTexture> _Nonnull {
    const auto sums = checked(image.gpu.upload(std::vector<imaging_mosaic_sum>(width * height)));
    const auto table = blank(image, width, height, MTLPixelFormatRGBA32Float);
    const test::metal::Dispatch summed{
        .entry = "imaging_mosaic_sums",
        .grid = MTLSizeMake((picture.width + imaging_mosaic_strip - 1U) / imaging_mosaic_strip, picture.height, 1U),
        .buffers = {{.index = 0U, .buffer = sums}},
        .textures = {{.index = 0U, .texture = picture}, {.index = 1U, .texture = pieces}}
    };
    run(image, {summed, kernel("imaging_mosaic_colors", table, {}, {{.index = 0U, .buffer = sums}})});
    return table;
}

auto flat_setting() -> imaging_mosaic_setting {
    return {
        .grout = {0.1F, 0.2F, 0.3F, 1.0F},
        .joint = 4.0F,
        .crown = 0.0F,
        .bevel = 0.0F,
        .incline = 0.0F,
        .lean = {.x = 0.0F, .y = 0.0F},
        .tilt = 0.0F,
        .variation = 0.0F,
        .roughness = 0.5F,
        .joint_roughness = 1.0F,
        .metal = 0.0F,
        .joint_metal = 0.0F,
        .seed = 0U,
        .lamp = {.toward = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .ambient = 1.0F, .spread = 0.0F, .polarized = 0.0F, .behind = 0.0F}
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The color of a piece is the mean of the pixels it covers, at the edge of the picture as in its middle", "[gpu][painting]") {
    constexpr NSUInteger width = 97;
    constexpr NSUInteger height = 61;
    constexpr std::uint32_t columns = 7;
    constexpr std::uint32_t rows = 5;
    const float scatter = GENERATE(0.0F, 1.0F);
    CAPTURE(scatter);
    with_image(width, height, [&](const Image& image) {
        const auto light = [](NSUInteger x, NSUInteger y) static {
            const float share = (x + y) % 7U == 0U ? 0.0F : x % 3U == 0U ? 0.5F : 1.0F;
            return std::array{share * static_cast<float>(x) / 32.0F, share * static_cast<float>(y) * 100.0F, share * -0.25F, share};
        };
        const auto picture = image.plane(width, height, light);
        const auto laid = laid_on(image, width, height);
        lattice(image, laid, {.columns = columns, .rows = rows, .cuts = {.scatter = scatter, .exponent = 2.0F, .wander = 0.0F, .seed = {.seed = 7, .draw = 0U, .stream = 0U}}});
        const auto pieces = drawn(image, laid);
        std::map<std::uint32_t, std::array<double, 4>> sums;
        std::ranges::for_each(std::views::enumerate(pieces), [&](const auto& row) {
            const auto [at, piece] = row;
            const auto place = static_cast<NSUInteger>(at);
            const auto color = light(place % width, place / width);
            auto& sum = sums[piece.number];
            std::ranges::transform(sum, color, sum.begin(), [](double held, float added) static { return held + added; });
        });
        CHECK_FALSE(sums.contains(0U));
        CHECK((scatter > 0.0F || sums.size() == std::size_t{columns} * rows));
        constexpr NSUInteger table_width = columns + (2U * imaging_mosaic_margin);
        const auto table = checked(image.gpu.read_texture<std::array<float, 4>>(colors_of(image, picture, laid.pieces, table_width, rows + (2U * imaging_mosaic_margin))));
        std::ranges::for_each(sums, [&](const auto& held) {
            const auto& [number, sum] = held;
            CAPTURE(number);
            const auto mean = [&](std::size_t lane) { return static_cast<float>(sum[lane] / sum[3]); };
            CHECK_THAT(table[number - 1U], Catch::Matchers::RangeEquals(std::array{mean(0), mean(1), mean(2), 1.0F}, test::Tolerance{1e-4}));
        });
    });
}

TEST_CASE("A piece on both sides of a seam takes one color, and one without a visible pixel takes none", "[gpu][painting]") {
    with_image(1, 1, [](const Image& image) static {
        constexpr std::array<std::uint32_t, 8> row{1U, 1U, 2U, 2U, 3U, 3U, 1U, 1U};
        constexpr std::array<std::array<float, 4>, row.size()> light{{{1, 0, 0, 1}, {1, 0, 0, 1}, {}, {}, {0, 0.5F, 0, 0.5F}, {0, 0, 0, 0.5F}, {3, 0, 0, 1}, {3, 0, 0, 1}}};
        const auto table = colors_of(image, image.plane(light, row.size()), numbers(image, row.size(), row), 3U, 1U);
        constexpr std::array<std::array<float, 4>, 3> expected{{{2, 0, 0, 1}, {}, {0, 0.5F, 0, 1}}};
        CHECK_THAT(checked(image.gpu.read_texture<std::array<float, 4>>(table)), Catch::Matchers::RangeEquals(expected));
    });
}

TEST_CASE("A flat face under light from all sides keeps its color, and the joint takes that of the grout across its width", "[gpu][painting]") {
    constexpr NSUInteger side = 32;
    with_image(side, side, [](const Image& image) static {
        const auto picture = image.solid({0.6F, 0.4F, 0.2F, 1.0F}, side, side);
        const auto laid = laid_on(image, side, side);
        lattice(image, laid, {.columns = 2U, .rows = 1U, .cuts = {.scatter = 0.0F, .exponent = 2.0F, .wander = 0.0F, .seed = {}}});
        const auto colors = colors_of(image, picture, laid.pieces, 2U + (2U * imaging_mosaic_margin), 1U + (2U * imaging_mosaic_margin));
        const test::metal::Dispatch set{
            .entry = "imaging_mosaic",
            .buffers = {{.index = 0U, .buffer = image.uniform(flat_setting())}},
            .textures = {{.index = 1U, .texture = picture}, {.index = 2U, .texture = laid.pieces}, {.index = 3U, .texture = laid.edges}, {.index = 4U, .texture = colors}}
        };
        const auto shown = image.pass(set);
        image.each_pixel(shown, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const auto apart = [](NSUInteger at, NSUInteger wall) static { return std::abs(static_cast<int>(2U * at + 1U) - static_cast<int>(2U * wall)); };
            const int nearest = std::min({apart(x, 0U), apart(x, side / 2U), apart(x, side), apart(y, 0U), apart(y, side)});
            const auto expected = nearest < 4 ? std::array{0.1F, 0.2F, 0.3F, 1.0F} : std::array{0.6F, 0.4F, 0.2F, 1.0F};
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-4}));
        });
    });
}

TEST_CASE("Rows of an even field give one tessera to each mark, of the size the field states and turned along it", "[gpu][painting]") {
    constexpr NSUInteger side = 48;
    constexpr float scale = 6.0F;
    constexpr float row_texels = 4.0F;
    constexpr float mark_texels = 6.0F;
    const float angle = GENERATE(0.0F, 0.4F, 1.2F);
    const float stagger = GENERATE(0.0F, 0.5F);
    CAPTURE(angle, stagger);
    with_image(1, 1, [&](const Image& image) {
        const auto extent = static_cast<NSUInteger>(scale) * side;
        const std::array across{-std::sin(angle) / row_texels, std::cos(angle) / row_texels};
        const std::array along{std::cos(angle) / mark_texels, std::sin(angle) / mark_texels};
        const auto facing = std::array{across[1], -across[0]};
        const auto sign = (facing[0] * along[0]) + (facing[1] * along[1]) > 0.0F ? 1.0F : -1.0F;
        const auto phases = image.plane(side, side, [&](NSUInteger x, NSUInteger y) {
            const std::array at{static_cast<float>(x) + 0.5F, static_cast<float>(y) + 0.5F};
            const float rows = (across[0] * at[0]) + (across[1] * at[1]);
            const float marks = sign * ((along[0] * at[0]) + (along[1] * at[1])) - (stagger * rows);
            return std::array{rows, marks, 0.0F, 0.0F};
        });
        const auto waves = image.solid({across[0], across[1], 1.0F / mark_texels, 1.0F}, side, side);
        const imaging_mosaic_laying laying{
            .extent = {.x = static_cast<float>(extent), .y = static_cast<float>(extent)},
            .half_extent = {},
            .columns = side,
            .rows = side,
            .stagger = stagger,
            .reach = 0.75F * scale * std::hypot(row_texels, mark_texels),
            .fitting = {.settled = 1.0F, .fitted = 0.0F, .slack = 0.1F}
        };
        const auto record = image.uniform(laying);
        const auto sites = blank(image, side, side, MTLPixelFormatRGBA32Uint);
        const auto owners = blank(image, side, side, MTLPixelFormatR32Uint);
        const auto laid = laid_on(image, extent, extent);
        run(image,
            {kernel("imaging_mosaic_rows", sites, {{.index = 1U, .texture = phases}, {.index = 2U, .texture = waves}}, {{.index = 0U, .buffer = record}}),
                kernel("imaging_mosaic_owners", owners, {{.index = 1U, .texture = sites}}, {{.index = 0U, .buffer = record}}),
                kernel("imaging_mosaic_tesserae",
                    laid.pieces,
                    {{.index = 1U, .texture = laid.edges}, {.index = 2U, .texture = sites}, {.index = 3U, .texture = owners}},
                    {{.index = 0U, .buffer = record}})});
        const auto pieces = drawn(image, laid);
        std::map<std::uint32_t, std::size_t> areas;
        std::ranges::for_each(pieces, [&areas](const Drawn_piece& piece) { areas[piece.number] += piece.edge[0] >= 0.0F ? 1U : 0U; });
        const auto bordering = std::views::indices(extent) | std::views::transform([&](NSUInteger at) {
            return std::array{pieces[at].number, pieces[(extent * (extent - 1U)) + at].number, pieces[at * extent].number, pieces[(at * extent) + extent - 1U].number};
        }) | std::views::join | std::ranges::to<std::set>();
        CHECK_FALSE(areas.contains(0U));
        const auto whole = areas | std::views::filter([&](const auto& held) { return !bordering.contains(held.first); }) | std::views::values | std::ranges::to<std::vector>();
        constexpr double expected = double{row_texels} * mark_texels * scale * scale;
        CHECK(whole.size() > 30U);
        CHECK_THAT(static_cast<double>(std::ranges::min(whole)), Catch::Matchers::WithinRel(expected, 0.06));
        CHECK_THAT(static_cast<double>(std::ranges::max(whole)), Catch::Matchers::WithinRel(expected, 0.06));
    });
}

TEST_CASE("A drawing gives glass its distance to the lead or to the glass it touches, and the lead the number beside it", "[gpu][painting]") {
    constexpr std::array<std::uint32_t, 15> row{1U, 1U, 1U, 1U, 0U, 0U, 0U, 2U, 2U, 2U, 2U, 2U, 3U, 3U, 3U};
    constexpr std::array<std::array<float, 3>, row.size()> expected{
        {{3.5F, -1, 3},
            {2.5F, -1, 3},
            {1.5F, -1, 3},
            {0.5F, -1, 3},
            {-0.5F, -1, 3},
            {-1.5F, 0, 3},
            {-0.5F, 1, 3},
            {0.5F, 1, 3},
            {1.5F, 1, 3},
            {2.5F, -1, 0},
            {1.5F, -1, 0},
            {0.5F, -1, 0},
            {0.5F, 1, 0},
            {1.5F, 1, 0},
            {2.5F, 1, 0}}
    };
    constexpr auto middle = 5UZ;
    with_image(row.size(), 1, [&](const Image& image) {
        const auto grid = [](NSUInteger lines) static { return MTLSizeMake(lines, 2U, 1U); };
        const imaging_distance_transform transform{
            .threshold = 0.5F, .first = 1U, .second = 1U, .complement = 1U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {.x = 1.0F, .y = 1.0F}
        };
        const auto drawing = numbers(image, row.size(), row);
        const auto leading = image.uniform(imaging_mosaic_leading{.line = 3.0F, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp});
        const auto storage = checked(image.gpu.upload(std::vector<std::byte>(imaging_distance_bytes(transform, row.size(), 1U))));
        const std::vector<test::metal::Buffer_binding> measured{{.index = 0U, .buffer = storage}, {.index = 1U, .buffer = image.uniform(transform)}};
        const auto mask = blank(image, row.size(), 1U, MTLPixelFormatRGBA32Float);
        const auto sites = blank(image, row.size(), 1U, MTLPixelFormatRGBA16Unorm);
        const auto field = blank(image, row.size(), 1U, MTLPixelFormatRGBA32Float);
        const auto laid = laid_on(image, row.size(), 1U);
        run(image,
            {kernel("imaging_mosaic_borders", mask, {{.index = 1U, .texture = drawing}}, {{.index = 0U, .buffer = leading}}),
                test::metal::Dispatch{.entry = "imaging_distance_rows", .grid = grid(1U), .buffers = measured, .textures = {{.index = 0U, .texture = mask}}},
                test::metal::Dispatch{.entry = "imaging_distance_columns", .grid = grid(row.size()), .buffers = measured, .textures = {{.index = 0U, .texture = mask}}},
                kernel("imaging_distance_sites", sites, {}, measured),
                kernel("imaging_distance_field", field, {}, measured),
                kernel("imaging_mosaic_drawing",
                    laid.pieces,
                    {{.index = 1U, .texture = laid.edges}, {.index = 2U, .texture = drawing}, {.index = 3U, .texture = sites}, {.index = 4U, .texture = field}},
                    {{.index = 0U, .buffer = leading}})});
        const auto pieces = drawn(image, laid);
        std::ranges::for_each(std::views::indices(row.size()) | std::views::filter([](std::size_t at) static { return at != middle; }), [&](std::size_t at) {
            CAPTURE(at);
            const auto& [number, edge] = pieces[at];
            CHECK(number == (row[at] != 0U ? row[at] : at < middle ? 1U : 2U));
            CHECK_THAT((std::array{edge[0], edge[1], edge[3]}), Catch::Matchers::RangeEquals(expected[at], test::Tolerance{1e-4}));
        });
        CHECK((pieces[middle].number == 1U || pieces[middle].number == 2U));
        CHECK_THAT(pieces[middle].edge[0], Catch::Matchers::WithinAbs(expected[middle][0], 1e-4));
    });
}

TEST_CASE("Site means average the fine image over each Voronoi cell and read the site itself where the cell leaves the image", "[gpu][painting]") {
    with_image(10, 10, [](const Image& image) static {
        constexpr NSUInteger reference = 64;
        constexpr NSUInteger fine = 32;
        constexpr float pitch = 8.0F;
        const auto source = image.solid({0.0F, 0.0F, 0.0F, 1.0F}, reference, reference);
        const auto ramp = image.plane(fine, fine, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / fine, static_cast<float>(y) / fine, 0.0F, 1.0F}; });
        Mosaic_sites settings{};
        settings.pitch = pitch;
        settings.cells.scale_x = 1.0F;
        settings.cells.scale_y = 1.0F;
        settings.cells.octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F};
        settings.cells.dimensions = 2;
        settings.cells.basis = metal_noise_basis_code_voronoi;
        settings.cells.voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 0.0F, .smoothness = 0.0F};
        const auto actual = image.pass("mosaic_site_means", {source, ramp}, {image.uniform(settings)});
        const auto expected = [](NSUInteger position) static {
            constexpr int origin = -5;
            const int cell = static_cast<int>(position) + origin;
            const float uv = ((static_cast<float>(cell) + 0.5F) * pitch / reference) + 0.5F;
            return std::clamp(uv * fine - 0.5F, 0.0F, fine - 1.0F) / fine;
        };
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{expected(x), expected(y), 0.0F, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

}
