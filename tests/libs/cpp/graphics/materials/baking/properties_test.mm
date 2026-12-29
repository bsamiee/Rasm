#import <Foundation/Foundation.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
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
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/materials/interface_digest.h"
#include "materials/library.hxx"
#include "metal/compute_harness.hxx"

namespace material {

namespace {

using test::material::answer;
using test::material::Baked;
using test::material::color_and_roughness;
using test::material::Library;
using test::material::Node;
using test::material::Region;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr Region first_square{.texel = 0x1p-9F, .width = 32U, .height = 32U};
constexpr Region first_tile{.texel = 0x1p-9F, .width = 32U, .height = 32U, .overlap = 0x1p-6F, .tiles = true};

constexpr imaging_relief_erosion rates{
    .storm = {.rain = 0.02F, .film = 0.1F, .fall = 0.002F, .storms = 4.0F},
    .ground = {.travel = 0x1p-5F, .soaking = 1.0F, .repose = 0.6F, .strength = 1.5F, .capacity = 0.1F, .abrasion = 10.0F, .settling = 40.0F}
};

constexpr imaging_relief_sky_view sky{.radius = 0.05F, .slices = 8U, .steps = 16U};

constexpr material_environment weather{.passes = {.exposure = &sky, .weathering = &rates, .finest = 0.005F}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Case {
    std::string name;
    std::vector<Node> chain;
};

struct Moments {
    double mean;
    double deviation;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto library() -> const Library& {
    [[clang::no_destroy]] static const Library opened = checked(Library::open(std::array{test::metal::companion_library()}));
    return opened;
}

auto chained(const material_stage& stage, const material_preset& preset) -> std::vector<Node> {
    auto chain = checked(library().chain("specimen_ground/mineral"));
    chain.push_back(test::material::node_of(stage, preset, stage.surfaces == 2U ? R"(, "with": [{"stage": "specimen_ground", "base": "iron"}])" : ""));
    return chain;
}

auto cases_of(const material_stage& stage) -> std::vector<Case> {
    return data::outcomes::borrowed(stage.presets, stage.preset_count)
           | std::views::transform([&](const material_preset& preset) { return Case{.name = std::format("{}/{}", stage.name, preset.name), .chain = chained(stage, preset)}; })
           | std::ranges::to<std::vector>();
}

auto each_case(std::invocable<const Case&, material_program&> auto check) -> void {
    std::ranges::for_each(library().stages(), [&](const material_stage& stage) {
        DYNAMIC_SECTION(stage.name) {
            std::ranges::for_each(cases_of(stage), [&](const Case& tried) { check(tried, *checked(library().program(tried.chain))); });
        }
    });
}

auto baked(material_program& program, Region region) -> Baked { return checked(test::material::bake(program, region)); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coarsened(const Baked& picture, std::uint32_t block, auto read) -> std::vector<double> {
    struct Integral {
        double covered;
        double visible;
        double over_coverage;
        double over_visibility;
    };

    const std::size_t across = picture.region.width / block;
    const std::size_t taps = std::size_t{block} * block;
    return std::views::indices(across * (picture.region.height / block)) | std::views::transform([&](std::size_t at) {
        const auto sum = std::ranges::fold_left(std::views::indices(taps), Integral{}, [&](Integral prior, std::size_t tap) {
            const auto x = at % across * block + tap % block;
            const auto y = at / across * block + tap / block;
            const auto covered = double(picture.at(material_property_coverage, x, y));
            const double visible = covered * double(picture.at(material_property_geometry_opacity, x, y));
            const auto value = double(read(picture, x, y));
            return Integral{
                .covered = prior.covered + covered,
                .visible = prior.visible + visible,
                .over_coverage = prior.over_coverage + covered * value,
                .over_visibility = prior.over_visibility + visible * value
            };
        });
        return sum.visible > 0.0 ? sum.over_visibility / sum.visible : sum.covered > 0.0 ? sum.over_coverage / sum.covered : 0.0;
    }) | std::ranges::to<std::vector>();
}

auto moments(const std::vector<double>& values) -> Moments {
    const auto count = double(values.size());
    const double mean = std::ranges::fold_left(values, 0.0, std::plus{}) / count;
    return {.mean = mean, .deviation = std::sqrt(std::ranges::fold_left(values, 0.0, [mean](double sum, double value) { return sum + (value - mean) * (value - mean); }) / count)};
}

auto reflectance(const Baked& picture, std::size_t x, std::size_t y) -> float { return color_and_roughness(picture, x, y)[1]; }

auto gloss(const Baked& picture, std::size_t x, std::size_t y) -> float { return color_and_roughness(picture, x, y)[3]; }

auto level(const Baked& picture, std::size_t x, std::size_t y) -> float { return picture.at(material_property_height, x, y); }

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SAFETY]

TEST_CASE("every material ends, bare, weathered and sampled, and no command of it holds the screen", "[native][ends][materials]") {
    constexpr double longest = 0.02;
    constexpr Region slab{.texel = 0x1p-9F, .width = 1100U, .height = 520U};
    const auto spent = [&](const Case& tried, const auto& work) {
        test::metal::report(std::format("{}\n", tried.name));
        const double before = library().usage().seconds;
        checked(work().transform([](const auto&) static {}));
        const auto used = library().usage();
        CAPTURE(tried.name, used.longest);
        REQUIRE(used.seconds > before);
        REQUIRE(used.longest <= longest);
        return used.seconds - before;
    };
    const auto formed = [&](const Case& tried, const Region& bare, const Region& worn) {
        const auto program = checked(library().program(tried.chain));
        return std::array{spent(tried, [&] { return test::material::bake(*program, bare); }), spent(tried, [&] { return test::material::bake(*program, worn, weather); }), spent(tried, [&] {
                              return test::material::sample(*program, std::size_t{bare.width} * bare.height);
                          })};
    };
    const auto tried = library().stages() | std::views::transform(cases_of) | std::views::join | std::ranges::to<std::vector>();
    const auto costs = tried | std::views::transform([&](const Case& each) { return formed(each, first_square, first_tile); }) | std::ranges::to<std::vector>();
    const auto costliest = std::ranges::max_element(costs, {}, [](const auto& seconds) static { return seconds.front(); });
    const auto grown = formed(tried[static_cast<std::size_t>(costliest - costs.begin())], slab, slab);
    CHECK(std::ranges::min(grown) > costliest->front());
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
        const auto given = answer([&](void** error) {
            const auto verified = material_interface_verify(materials_interface_digest);
            return verified == scheduling_status_done ? material_library_open(queue, &shaders, 1U, nullptr, std::out_ptr(made), error) : verified;
        });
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
    const auto listed = library().stages();
    std::ranges::for_each(listed, [&](const material_stage& stage) {
        CAPTURE(stage.name);
        CHECK(std::ranges::count(listed, std::string_view{stage.name}, [](const material_stage& other) static { return std::string_view{other.name}; }) == 1);
    });
}

// --- [PROPERTIES]

TEST_CASE("two threads of one library bake what one thread bakes alone", "[native][gpu][materials]") {
    constexpr std::size_t stages = 8U;
    const auto tried =
        library().stages() | std::views::take(stages) | std::views::transform([](const material_stage& stage) static { return cases_of(stage).front(); }) | std::ranges::to<std::vector>();
    const auto work = [&](const Library& from) {
        return tried
               | std::views::transform([&](const Case& each) { return from.program(each.chain).and_then([](const auto& program) static { return test::material::bake(*program, first_square); }); })
               | std::ranges::to<std::vector>();
    };
    const auto shared = checked(Library::open(std::array{test::metal::companion_library()}));
    std::array<std::vector<std::expected<Baked, test::metal::Compute_error>>, 2> together;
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
    const auto alone = work(library());
    std::ranges::for_each(std::views::indices(tried.size()), [&](std::size_t at) {
        CAPTURE(tried[at].name);
        const auto wanted = checked(alone[at]);
        REQUIRE_FALSE(wanted.values.empty());
        std::ranges::for_each(together, [&](const auto& run) {
            const auto made = checked(run[at]);
            CHECK(std::ranges::equal(std::as_bytes(std::span{made.values}), std::as_bytes(std::span{wanted.values})));
        });
    });
}

TEST_CASE("a bake holds the same texels at any split and origin", "[native][gpu][materials]") {
    constexpr std::uint32_t across = 120U;
    constexpr std::uint32_t down = 7U;
    constexpr float texel = 0x1p-10F;
    constexpr Region whole{.origin = {across * texel, down * texel}, .texel = texel, .width = 160U, .height = 24U};
    constexpr Region part{
        .origin = whole.origin,
        .texel = whole.texel,
        .width = whole.width - across,
        .height = whole.height - down,
        .first = {.x = across, .y = down},
        .source_width = whole.width,
        .source_height = whole.height
    };
    each_case([&](const Case& tried, material_program& program) {
        const auto first = baked(program, whole);
        const auto second = baked(program, part);
        const auto moved = std::ranges::count_if(std::views::indices(second.values.size()), [&](std::size_t at) {
            const std::size_t property = at % Baked::lanes;
            const std::size_t x = at / Baked::lanes % part.width;
            const std::size_t y = at / Baked::lanes / part.width;
            return std::bit_cast<std::uint32_t>(second.at(property, x, y)) != std::bit_cast<std::uint32_t>(first.at(property, x + across, y + down));
        });
        CAPTURE(tried.name);
        CHECK(moved == 0);
    });
}

TEST_CASE("a tile closes without a seam", "[native][gpu][materials]") {
    constexpr std::size_t side = 256U;
    constexpr Region tile{.texel = 0x1p-8F, .width = side, .height = side, .overlap = 0.125F, .tiles = true};
    each_case([&](const Case& tried, material_program& program) {
        const auto picture = baked(program, tile);
        const auto closes = [&](std::string_view channel, auto read, double unseen) {
            std::ranges::for_each(std::array{true, false}, [&](bool columns) {
                const auto jumps = std::views::indices(side) | std::views::transform([&](std::size_t line) {
                    const std::size_t next = (line + 1U) % side;
                    return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::size_t at) {
                        return sum + std::abs(double(columns ? read(picture, next, at) - read(picture, line, at) : read(picture, at, next) - read(picture, at, line)));
                    });
                }) | std::ranges::to<std::vector>();
                CAPTURE(tried.name, channel, columns);
                CHECK(jumps.back() <= 1.25 * std::ranges::max(jumps | std::views::take(side - 1U)) + unseen * double(side));
            });
        };
        closes("reflectance", reflectance, 1.0e-4);
        closes("height", level, 1.0e-6);
        closes("roughness", gloss, 1.0e-4);
    });
}

TEST_CASE("the first column of a tile with the widest feather is the ground that follows its last", "[native][gpu][materials]") {
    constexpr std::uint32_t side = 256U;
    constexpr Region tile{.texel = 0x1p-8F, .width = side, .height = side, .overlap = 1.0F, .tiles = true};
    constexpr Region beyond{.origin = {side * tile.texel, 0.0F}, .texel = tile.texel, .width = side, .height = side, .tiles = true};
    const auto program = checked(library().program(checked(library().chain("specimen_ground/mineral"))));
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
    constexpr Region fine{.texel = 0x1p-11F, .width = 256U, .height = 256U};
    constexpr Region coarse{.texel = fine.texel * block, .width = fine.width / block, .height = fine.height / block, .reduction = block};
    each_case([&](const Case& tried, material_program& program) {
        const auto detail = baked(program, fine);
        const auto overview = baked(program, coarse);
        const auto agrees = [&](std::string_view channel, const std::vector<double>& want, auto read, double unseen) {
            const auto measured =
                std::views::indices(want.size()) | std::views::transform([&](std::size_t at) { return double(read(overview, at % overview.region.width, at / overview.region.width)); });
            const auto [mean, deviation] = moments(std::views::zip_transform(std::minus{}, measured, want) | std::ranges::to<std::vector>());
            CAPTURE(tried.name, channel, mean, deviation);
            CHECK(std::hypot(mean, deviation) <= std::max(unseen, 0.5 * moments(want).deviation));
            CHECK(std::abs(mean) <= unseen);
        };
        const auto steepness = [&](std::uint32_t axis) {
            const auto slope = [axis](const Baked& from, std::size_t x, std::size_t y) { return double(from.at(material_property_slope + axis, x, y)); };
            const auto power = [slope](const Baked& from, std::size_t x, std::size_t y) {
                const auto value = slope(from, x, y);
                return value * value;
            };
            return std::views::zip_transform([](double square, double mean) static { return square - mean * mean; }, coarsened(detail, block, power), coarsened(detail, block, slope))
                   | std::ranges::to<std::vector>();
        };
        const auto lobe = [](const Baked& from, std::size_t x, std::size_t y) static {
            return std::pow(double(from.at(material_property_specular_roughness, x, y)), 4.0) + double(from.at(material_property_slope_variance, x, y));
        };
        const auto widened = std::views::zip_transform(
                                 [](double own, double x, double y) static { return std::sqrt(std::sqrt(std::min(1.0, own + x + y))); }, coarsened(detail, block, lobe), steepness(0U), steepness(1U))
                             | std::ranges::to<std::vector>();
        const auto color = coarsened(detail, block, reflectance);
        agrees("reflectance", color, reflectance, 0.03 * moments(color).mean);
        agrees("height", coarsened(detail, block, level), level, 0.02 * double(coarse.texel));
        agrees("roughness", widened, gloss, 0.04);
    });
}

TEST_CASE("slopes are the change of the height", "[native][gpu][materials]") {
    constexpr Region close{.texel = 0x1p-13F, .width = 128U, .height = 128U, .row_mask = material_stored_rows(material_property_height, material_property_coat_height)};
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
                    const auto read = [&](const Baked& picture, std::size_t property) { return double(picture.at(property, at % close.width, at / close.width)); };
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
    const std::array chain{
        Node{.stage = "material_adjustment", .text = R"({"stage":"material_adjustment","property":"geometry_opacity","operation":"over","value":[0,0,0,0],"share":1})"},
        Node{.stage = "material_layer", .text = R"({"stage":"material_layer","base":"grating","share":0.75,"with":[{"stage":"material_alloy","base":"iron"}]})"}
    };
    const auto piece = baked(*checked(library().program(chain)), {.texel = 0x1p-10F, .width = 4U, .height = 4U, .row_mask = rows});
    const auto read = [&](material_property name) { return piece.at(name, 0U, 0U); };
    CHECK(read(material_property_geometry_opacity) < 1.0e-6F);
    CHECK(std::abs(read(material_property_sheet_coverage) - 0.75F) < 1.0e-6F);
    CHECK(std::abs(read(material_property_reverse_height) - 0.001F) < 1.0e-6F);
    CHECK(std::abs(read(material_property_sheet_height) - read(material_property_reverse_height) - 0.024F) < 1.0e-6F);
    CHECK(read(material_property_reverse_color) < read(material_property_sheet_color));
}

TEST_CASE("no two units share an identity", "[native][gpu][materials]") {
    constexpr std::size_t side = 512U;
    const auto units = [](std::span<const Node> chain, float texel) static {
        const float middle = -0.5F * side * texel;
        const auto picture =
            baked(*checked(library().program(chain)), {.origin = {middle, middle}, .texel = texel, .width = side, .height = side, .row_mask = material_stored_rows(material_property_element)});
        return std::views::indices(side * side) | std::views::transform([&](std::size_t at) {
            const auto half = [&](std::size_t lane) { return static_cast<std::uint32_t>(picture.at(material_property_element + lane, at % side, at / side)); };
            return half(0U) | half(1U) << 16U;
        }) | std::ranges::to<std::vector>();
    };
    const auto grid = [&](std::string_view name, float texel) { return units(checked(library().chain(name)), texel); };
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
    const auto mixture = std::ranges::find(library().stages(), std::string_view{"material_mixture"}, &material_stage::name);
    REQUIRE(mixture != library().stages().end());
    std::ranges::for_each(cases_of(*mixture), [&](const Case& tried) {
        CAPTURE(tried.name);
        const auto mixed = units(tried.chain, step);
        CHECK(std::ranges::all_of(std::views::indices(mixed.size()), [&](std::size_t at) { return mixed[at] == mineral[at] || mixed[at] == iron[at]; }));
    });
}

}
