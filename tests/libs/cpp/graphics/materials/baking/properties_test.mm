#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <flat_set>
#include <format>
#include <functional>
#include <latch>
#include <memory>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/interface.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/kernel.h"
#include "materials/answers.hxx"
#include "materials/library.hxx"
#include "metal/compute_harness.hxx"

namespace material {

namespace {

using test::material::answer;
using test::material::Baked;
using test::material::Library;
using test::material::Region;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr Region first_square{.texel = 0x1p-9F, .width = 32U};
constexpr Region first_tile{.texel = first_square.texel, .width = first_square.width, .overlap = 0x1p-6F, .tiles = true};

constexpr imaging_relief_erosion rates{
    .storm = {.rain = 0.02F, .film = 0.1F, .fall = 0.002F, .storms = 4.0F},
    .ground = {.travel = 0x1p-5F, .soaking = 1.0F, .repose = 0.6F, .strength = 1.5F, .capacity = 0.1F, .abrasion = 10.0F, .settling = 40.0F}
};

constexpr imaging_relief_sky_view sky{.radius = 0.05F, .slices = 8U, .steps = 16U};

constexpr material_environment weather{.passes = {.exposure = &sky, .weathering = &rates, .finest = 0.005F}};

constexpr std::array channels{"reflectance", "height", "roughness"};

// --- [TYPES] ---------------------------------------------------------------------------

struct Case {
    std::string name;
    std::string design;
};

struct Moments {
    simd_double3 mean;
    simd_double3 variance;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto library() -> const Library& {
    [[clang::no_destroy]] static const Library opened = checked(Library::open(std::array{test::metal::companion_library()}));
    return opened;
}

auto cases_of(const material_stage& stage) {
    const std::string_view other = stage.surfaces == 2U ? R"(, "with": [{"stage": "specimen_ground", "base": "iron"}])" : "";
    return data::outcomes::borrowed(stage.presets, stage.preset_count) | std::views::transform([name = stage.name, other](const material_preset& preset) {
        return Case{
            .name = std::format("{}/{}", name, preset.name),
            .design = std::format(R"({{"formed": [{{"stage": "specimen_ground", "base": "mineral"}}, {{"stage": "{}", "base": "{}"{}}}]}})", name, preset.name, other)
        };
    });
}

auto each_case(std::invocable<const Case&, material_program&> auto check) -> void {
    std::ranges::for_each(library().stages(), [&](const material_stage& stage) {
        DYNAMIC_SECTION(stage.name) {
            std::ranges::for_each(cases_of(stage), [&](const Case& tried) { check(tried, *checked(library().compile(tried.design))); });
        }
    });
}

auto baked(material_program& program, Region region) -> Baked { return checked(library().bake(program, region)); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coarsened(const Baked& picture, std::uint32_t block) {
    struct Integral {
        simd_double4 surface;
        simd_double4 slopes;
    };

    struct Block {
        Integral covered;
        Integral visible;
    };

    const std::size_t across = picture.region.width / block;
    const std::size_t taps = std::size_t{block} * block;
    return std::views::indices(across * (picture.region.height / block)) | std::views::transform([&](std::size_t at) {
        const auto sum = std::ranges::fold_left(std::views::indices(taps), Block{}, [&](const Block& prior, std::size_t tap) {
            const auto index = (at / across * block + tap / block) * picture.region.width + at % across * block + tap % block;
            const auto read = [&](std::size_t property) { return double(picture.at(property, index)); };
            const auto covered = read(material_property_coverage);
            const auto lobe = std::pow(read(material_property_specular_roughness), 4.0) + read(material_property_slope_variance);
            const simd_double4 surface{double(picture.color_and_roughness(index)[1]), read(material_property_height), lobe, 1.0};
            const auto x = read(material_property_slope);
            const auto y = read(material_property_slope + 1U);
            const simd_double4 slopes{x, y, x * x, y * y};
            const auto add = [&](const Integral& from, double weight) { return Integral{.surface = from.surface + weight * surface, .slopes = from.slopes + weight * slopes}; };
            return Block{.covered = add(prior.covered, covered), .visible = add(prior.visible, covered * read(material_property_geometry_opacity))};
        });
        const auto& weighted = sum.visible.surface.w > 0.0 ? sum.visible : sum.covered;
        const auto weight = weighted.surface.w;
        const auto [surface, slopes] = weight > 0.0 ? Integral{.surface = weighted.surface / weight, .slopes = weighted.slopes / weight} : Integral{};
        const auto variance = slopes.zw - slopes.xy * slopes.xy;
        return simd_double3{surface.x, surface.y, std::sqrt(std::sqrt(std::min(1.0, surface.z + variance.x + variance.y)))};
    }) | std::ranges::to<std::vector>();
}

auto properties(const Baked& picture, std::size_t index) -> simd_float3 {
    const auto color = picture.color_and_roughness(index);
    return {color[1], picture.at(material_property_height, index), color[3]};
}

auto moments(std::span<const simd_double3> values) -> Moments {
    const auto count = double(values.size());
    const auto mean = std::ranges::fold_left(values, simd_double3{}, std::plus{}) / count;
    const auto square = [mean](simd_double3 sum, simd_double3 value) { return sum + (value - mean) * (value - mean); };
    return {.mean = mean, .variance = std::ranges::fold_left(values, simd_double3{}, square) / count};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SAFETY]

TEST_CASE("every material ends, bare, weathered and sampled, and no command of it holds the screen", "[native][ends][materials]") {
    constexpr double longest = 0.02;
    constexpr Region slab{.texel = first_square.texel, .width = 1100U, .height = 520U};
    const auto formed = [&](const Case& tried, const Region& bare, const Region& worn) {
        const auto program = checked(library().compile(tried.design));
        const auto spent = [&](const auto& work) {
            test::metal::report(std::format("{}\n", tried.name));
            const double before = library().usage().seconds;
            const auto used = checked(work().transform([](const auto&...) static { return library().usage(); }));
            CAPTURE(tried.name, used.longest);
            REQUIRE(used.seconds > before);
            REQUIRE(used.longest <= longest);
            return used.seconds - before;
        };
        const auto sample = [&] {
            @autoreleasepool {
                constexpr std::size_t side = 512U;
                constexpr float step = 1.0F / side;
                const auto points = std::views::indices(std::size_t{bare.width} * bare.height) | std::views::transform([](std::size_t at) static {
                    const auto row = at / side;
                    return packed_float3{.x = static_cast<float>(at % side) * step, .y = static_cast<float>(row) * step};
                }) | std::ranges::to<std::vector>();
                std::vector<packed_float4> values(points.size());
                return test::material::accepted(answer(material_program_sample, program.get(), points.data(), points.size(), step, material_property_color, values.data()));
            }
        };
        return std::array{spent([&] { return library().bake(*program, bare); }), spent([&] { return library().bake(*program, worn, weather); }), spent(sample)};
    };
    auto cases = library().stages() | std::views::transform(cases_of) | std::views::join;
    const auto [seconds, costliest] = std::ranges::fold_left(cases, std::pair{0.0, Case{}}, [&](auto best, Case tried) {
        const auto cost = formed(tried, first_square, first_tile).front();
        return cost > best.first ? std::pair{cost, std::move(tried)} : std::move(best);
    });
    const auto grown = formed(costliest, slab, slab);
    CHECK(std::ranges::min(grown) > seconds);
}

// --- [REFUSALS]

TEST_CASE("a listing that differs from its shader library opens none", "[refusals][materials]") {
    const auto path = test::metal::companion_library();
    const id<MTLDevice> device = checked(test::metal::default_device());
    const id<MTL4CommandQueue> queue = checked(test::metal::present([device newMTL4CommandQueue], test::metal::Compute_failure::queue, "Cannot create MTL4CommandQueue"));
    NSData* const beside = [NSData dataWithContentsOfFile:test::metal::ns_string(std::filesystem::path{path}.replace_extension("json").native())];
    REQUIRE(beside != nil);
    const auto opens = [&](std::string_view reason, scheduling_status status, const auto& change) {
        NSMutableDictionary* const listing =
            checked(test::metal::present([NSJSONSerialization JSONObjectWithData:beside options:NSJSONReadingMutableContainers error:nil], test::metal::Compute_failure::library, "listing"));
        change(listing);
        NS_VALID_UNTIL_END_OF_SCOPE NSData* const stated = [NSJSONSerialization dataWithJSONObject:listing options:0U error:nil];
        const material_source shaders{.shaders = {.path = path.c_str()}, .listing = static_cast<const char*>(stated.bytes), .listing_size = stated.length};
        std::unique_ptr<material_library, std::constant_wrapper<material_library_destroy>> made;
        const auto given = answer(test::material::open_library, queue, std::span{&shaders, 1UZ}, std::out_ptr(made));
        const bool opened = made != nullptr;
        CAPTURE(reason, given.message);
        CHECK(given.status == status);
        CHECK(opened == (status == scheduling_status_done));
        CHECK(given.message.contains("specimen_ground") == (status != scheduling_status_done));
    };
    opens("as written", scheduling_status_done, [](NSMutableDictionary*) static {});
    opens("made from other headers", scheduling_status_unsupported, [](NSMutableDictionary* listing) static { listing[@"digest"] = @"absent"; });
    opens("a control beyond the end of its record", scheduling_status_invalid, [](NSMutableDictionary* listing) static {
        NSArray<NSDictionary*>* const records = listing[@"records"];
        const auto ground = [records indexOfObjectPassingTest:^BOOL(NSDictionary* record, NSUInteger, BOOL*) {
            return [static_cast<NSString*>(record[@"name"]) isEqualToString:@"specimen_ground"];
        }];
        NSArray<NSMutableDictionary*>* const controls = records[ground][@"parameters"];
        controls.lastObject[@"offset"] = records[ground][@"size"];
    });
}

TEST_CASE("every stage is listed once", "[refusals][materials]") {
    auto listed = library().stages();
    const auto names = listed | std::views::transform(&material_stage::name) | std::ranges::to<std::flat_multiset<std::string_view>>();
    std::ranges::for_each(listed, [&](const material_stage& stage) {
        CAPTURE(stage.name);
        CHECK(names.count(stage.name) == 1U);
    });
}

// --- [PROPERTIES]

TEST_CASE("two threads of one library bake what one thread bakes alone", "[native][gpu][materials]") {
    constexpr std::size_t stages = 8U;
    const auto tried =
        library().stages() | std::views::take(stages) | std::views::transform([](const material_stage& stage) static { return cases_of(stage).front(); }) | std::ranges::to<std::vector>();
    const auto work = [&](const Library& from) {
        return tried
               | std::views::transform([&](const Case& each) { return from.compile(each.design).and_then([&](const auto& program) { return from.bake(*program, first_square); }); })
               | std::ranges::to<std::vector>();
    };
    const auto shared = checked(Library::open(std::array{test::metal::companion_library()}));
    std::array<decltype(work(shared)), 2> together;
    {
        std::latch start{std::ssize(together)};
        std::array<std::jthread, together.size()> workers;
        std::ranges::transform(together, workers.begin(), [&](auto& baked_there) {
            return std::jthread{[&] {
                start.arrive_and_wait();
                baked_there = work(shared);
            }};
        });
    }
    auto alone = work(library());
    std::ranges::for_each(std::views::indices(tried.size()), [&](std::size_t at) {
        CAPTURE(tried[at].name);
        const auto wanted = checked(std::move(alone[at]));
        REQUIRE_FALSE(wanted.values.empty());
        std::ranges::for_each(together, [&](auto& run) {
            const auto made = checked(std::move(run[at]));
            CHECK(std::ranges::equal(std::as_bytes(std::span{made.values}), std::as_bytes(std::span{wanted.values})));
        });
    });
}

TEST_CASE("a bake holds the same texels at any split and origin", "[native][gpu][materials]") {
    constexpr shading_kernel_origin split{.x = 120U, .y = 7U};
    constexpr float texel = 0x1p-10F;
    constexpr Region whole{.origin = {split.x * texel, split.y * texel}, .texel = texel, .width = 160U, .height = 24U};
    constexpr Region part{.origin = whole.origin, .texel = whole.texel, .width = whole.width - split.x, .height = whole.height - split.y, .first = split};
    each_case([&](const Case& tried, material_program& program) {
        const auto first = baked(program, whole);
        const auto second = baked(program, part);
        const auto moved = std::ranges::count_if(std::views::indices(second.values.size()), [&](std::size_t at) {
            const std::size_t property = at % Baked::lanes;
            const std::size_t index = at / Baked::lanes;
            return std::bit_cast<std::uint32_t>(second.at(property, index)) != std::bit_cast<std::uint32_t>(first.at(property, index % part.width + part.first.x, index / part.width + part.first.y));
        });
        CAPTURE(tried.name);
        CHECK(moved == 0);
    });
}

TEST_CASE("a tile closes without a seam", "[native][gpu][materials]") {
    constexpr std::size_t side = 256U;
    constexpr Region tile{.texel = 1.0F / side, .width = side, .overlap = 0.125F, .tiles = true};
    each_case([&](const Case& tried, material_program& program) {
        const auto picture = baked(program, tile);
        constexpr simd_double3 unseen{1.0e-4, 1.0e-6, 1.0e-4};
        std::ranges::for_each(std::array{1UZ, side}, [&](std::size_t stride) {
            const auto along = side / stride;
            const auto jumps = std::views::indices(side) | std::views::transform([&](std::size_t line) {
                const std::size_t next = (line + 1U) % side;
                return std::ranges::fold_left(std::views::indices(side), simd_double3{}, [&](simd_double3 sum, std::size_t at) {
                    const auto read = [&](std::size_t from) { return properties(picture, from * stride + at * along); };
                    return sum + simd_double(simd_abs(read(next) - read(line)));
                });
            }) | std::ranges::to<std::vector>();
            std::ranges::for_each(std::views::indices(channels.size()), [&](std::size_t lane) {
                const auto inside = jumps | std::views::take(side - 1U) | std::views::transform([lane](const auto& jump) { return jump[lane]; });
                CAPTURE(tried.name, channels[lane], stride);
                CHECK(jumps.back()[lane] <= 1.25 * std::ranges::max(inside) + unseen[lane] * double(side));
            });
        });
    });
}

TEST_CASE("the first column of a tile with the widest feather is the ground that follows its last", "[native][gpu][materials]") {
    constexpr std::uint32_t side = 256U;
    constexpr Region tile{.texel = 1.0F / side, .width = side, .overlap = 1.0F, .tiles = true};
    constexpr Region beyond{.origin = {side * tile.texel, 0.0F}, .texel = tile.texel, .width = side, .tiles = true};
    const auto program = checked(library().program("specimen_ground/mineral"));
    const auto closed = baked(*program, tile);
    const auto following = baked(*program, beyond);
    const auto differs = [&](std::size_t property) {
        return std::ranges::count_if(std::views::iota(std::size_t{side / 2U}, std::size_t{side}),
            [&](std::size_t y) { return std::bit_cast<std::uint32_t>(closed.at(property, 0U, y)) != std::bit_cast<std::uint32_t>(following.at(property, 0U, y)); });
    };
    CHECK(differs(material_property_element) == 0);
    CHECK(differs(material_property_base_metalness) == 0);
    CHECK(differs(material_property_height) == 0);
}

TEST_CASE("a coarse bake is the mean of a fine one", "[native][gpu][materials]") {
    constexpr std::uint32_t block = 8U;
    constexpr Region fine{.texel = 0x1p-11F, .width = 256U};
    constexpr Region coarse{.texel = fine.texel * block, .width = fine.width / block, .reduction = block};
    each_case([&](const Case& tried, material_program& program) {
        const auto detail = baked(program, fine);
        const auto overview = baked(program, coarse);
        const auto expected = coarsened(detail, block);
        const auto difference = std::views::indices(expected.size()) | std::views::transform([&](std::size_t at) { return simd_double(properties(overview, at)) - expected[at]; });
        const auto [mean, variance] = moments(difference | std::ranges::to<std::vector>());
        const auto [reference, spread] = moments(expected);
        const simd_double3 unseen{0.03 * reference.x, 0.02 * double(coarse.texel), 0.04};
        std::ranges::for_each(std::views::indices(channels.size()), [&](std::size_t lane) {
            const auto deviation = std::sqrt(variance[lane]);
            CAPTURE(tried.name, channels[lane], mean[lane], deviation);
            CHECK(std::hypot(mean[lane], deviation) <= std::max(unseen[lane], 0.5 * std::sqrt(spread[lane])));
            CHECK(std::abs(mean[lane]) <= unseen[lane]);
        });
    });
}

TEST_CASE("slopes are the change of the height", "[native][gpu][materials]") {
    constexpr Region close{.texel = 0x1p-13F, .width = 128U, .row_mask = material_stored_rows(material_property_height, material_property_coat_height)};
    constexpr float step = close.texel / 16.0F;
    constexpr std::size_t count = std::size_t{close.width} * close.height;
    each_case([&](const Case& tried, material_program& program) {
        const auto center = baked(program, close);
        std::ranges::for_each(std::views::indices(2UZ), [&](std::size_t axis) {
            const auto displaced = [&](float delta) {
                Region sample = close;
                sample.origin[axis] += delta;
                return baked(program, sample);
            };
            const auto before = displaced(-step);
            const auto after = displaced(step);
            const auto follows = [&](std::size_t height, std::size_t slope) {
                const auto departs = [&](std::size_t at) {
                    const auto read = [&](const Baked& picture, std::size_t property) { return double(picture.at(property, at)); };
                    const std::array stated{read(before, slope + axis), read(center, slope + axis), read(after, slope + axis)};
                    const double mean = (stated[0] + 4.0 * stated[1] + stated[2]) / 6.0;
                    const double measured = (read(after, height) - read(before, height)) / (2.0 * double(step));
                    return !(std::abs(measured - mean) <= 0.02 + 0.1 * std::abs(mean) + std::ranges::max(stated) - std::ranges::min(stated));
                };
                CAPTURE(tried.name, height, axis);
                CHECK(static_cast<std::size_t>(std::ranges::count_if(std::views::indices(count), departs)) <= count / 50U);
            };
            follows(material_property_height, material_property_slope);
            follows(material_property_coat_height, material_property_coat_slope);
        });
    });
}

TEST_CASE("a freestanding sheet keeps its depth, reverse and coverage over an open support", "[native][gpu][materials]") {
    constexpr auto rows = material_stored_rows(material_property_geometry_opacity, material_property_sheet_height, material_property_reverse_color, material_property_sheet_color);
    constexpr std::string_view sheet = R"({"formed":[
        {"stage":"material_adjustment","property":"geometry_opacity","operation":"over","value":[0,0,0,0],"share":1},
        {"stage":"material_layer","base":"grating","share":0.75,"with":[{"stage":"material_alloy","base":"iron"}]}
    ]})";
    const auto piece = baked(*checked(library().compile(sheet)), {.texel = 0x1p-10F, .width = 4U, .row_mask = rows});
    const auto read = [&](material_property name) { return piece.at(name, 0U); };
    CHECK(read(material_property_geometry_opacity) < 1.0e-6F);
    CHECK(std::abs(read(material_property_sheet_coverage) - 0.75F) < 1.0e-6F);
    CHECK(std::abs(read(material_property_reverse_height) - 0.001F) < 1.0e-6F);
    CHECK(std::abs(read(material_property_sheet_height) - read(material_property_reverse_height) - 0.024F) < 1.0e-6F);
    CHECK(read(material_property_reverse_color) < read(material_property_sheet_color));
}

TEST_CASE("no two units share an identity", "[native][gpu][materials]") {
    constexpr std::size_t side = 512U;
    const auto units = [](material_program& program, float texel) static {
        const float middle = -0.5F * side * texel;
        const auto picture = baked(program, {.origin = {middle, middle}, .texel = texel, .width = side, .row_mask = material_stored_rows(material_property_element)});
        return std::views::indices(side * side) | std::views::transform([&](std::size_t at) {
            const auto half = [&](std::size_t lane) { return static_cast<std::uint32_t>(picture.at(material_property_element + lane, at)); };
            return half(0U) | half(1U) << 16U;
        }) | std::ranges::to<std::vector>();
    };
    const auto grid = [&](std::string_view name, float texel) { return units(*checked(library().program(name)), texel); };
    const auto tiled = [&](std::span<const std::uint32_t> keys, std::size_t pitch) {
        CAPTURE(pitch);
        const auto span = side / pitch;
        const auto distinct =
            std::views::indices(span * span) | std::views::transform([&](std::size_t place) { return keys[(place / span * side + place % span) * pitch]; }) | std::ranges::to<std::set>();
        CHECK(distinct.size() == span * span);
        CHECK(std::ranges::all_of(std::views::indices(keys.size()), [&](std::size_t at) {
            const auto x = at % side;
            const auto y = at / side;
            return keys[at] == keys[(y - y % pitch) * side + x - x % pitch];
        }));
    };
    tiled(grid("specimen_ground/mineral+material_units/grid", 0x1p-5F), 16U);
    constexpr float step = 0x1p-8F;
    const auto mineral = grid("specimen_ground/mineral", step);
    const auto iron = grid("specimen_ground/iron", step);
    tiled(mineral, 16U);
    tiled(iron, 8U);
    auto stages = library().stages();
    const auto mixture = std::ranges::find(stages, std::string_view{"material_mixture"}, &material_stage::name);
    REQUIRE(mixture != stages.end());
    std::ranges::for_each(cases_of(*mixture), [&](const Case& tried) {
        CAPTURE(tried.name);
        const auto mixed = units(*checked(library().compile(tried.design)), step);
        CHECK(std::ranges::all_of(std::views::indices(mixed.size()), [&](std::size_t at) { return mixed[at] == mineral[at] || mixed[at] == iron[at]; }));
    });
}

}
