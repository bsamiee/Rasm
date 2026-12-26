#import <Foundation/Foundation.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <poll.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <latch>
#include <map>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "materials/bakery.hpp"
#include "metal/compute_harness.hpp"

namespace material {

namespace {

using test::material::answer;
using test::material::Baked;
using test::material::Bakery;
using test::material::Formed;
using test::material::Region;
using test::material::seen;
using test::material::viewed;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view running = " runs\n";

constexpr Region first_square{.texel = 0x1p-9F, .width = 32U, .height = 32U};
constexpr Region first_tile{.texel = 0x1p-9F, .width = 32U, .height = 32U, .overlap = 0x1p-6F, .tiles = true};

constexpr Relief_weathering rates{
    .drift = {0.0F, 1.0F}, .steps = 16U, .rain = 0.002F, .evaporation = 1.0F, .fall = 0.002F, .repose = 0.6F, .strength = 1.5F, .mobility = 0.8F, .capacity = 4.0F, .abrasion = 10.0F, .settling = 40.0F
};

constexpr Relief_exposure sky{.radius = 0.05F, .slices = 8U, .steps = 16U};

constexpr material_environment weather{.passes = {.exposure = &sky, .weathering = &rates, .finest = 0.005F}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Case {
    std::string name;
    std::vector<Formed> chain;
};

struct Moments {
    double mean;
    double deviation;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto bakery() -> const Bakery& {
    [[clang::no_destroy]] static const Bakery opened = checked(Bakery::open(std::array{test::metal::companion_library()}));
    return opened;
}

auto chained(const material_stage& stage, Formed formed) -> std::vector<Formed> {
    auto chain = std::array{"specimen_ground/mineral", "specimen_ground/iron"} | std::views::take(stage.surfaces) | std::views::transform([](const char* name) static {
        return checked(bakery().chain(name)).front();
    }) | std::ranges::to<std::vector>();
    formed.before = 1U;
    formed.second = stage.surfaces == 2U ? 2U : 0U;
    chain.push_back(std::move(formed));
    return chain;
}

auto cases_of(const material_stage& stage) -> std::vector<Case> {
    return viewed(stage.presets, stage.preset_count) | std::views::transform([&](const material_preset& preset) {
        return Case{.name = std::format("{}/{}", stage.name, preset.name), .chain = chained(stage, test::material::formed(stage, preset))};
    }) | std::ranges::to<std::vector>();
}

auto cases() -> std::vector<Case> { return bakery().stages() | std::views::transform(cases_of) | std::views::join | std::ranges::to<std::vector>(); }

auto each_case(std::invocable<const Case&> auto check) -> void {
    std::ranges::for_each(bakery().stages(), [&](const material_stage& stage) {
        DYNAMIC_SECTION(stage.name) { std::ranges::for_each(cases_of(stage), check); }
    });
}

auto baked(std::span<const Formed> chain, Region region) -> Baked { return checked(bakery().bake(chain, region)); }

auto spent(const auto& work) -> material_usage {
    const double before = bakery().usage().seconds;
    checked(work().transform([](const auto&) static {}));
    const auto after = bakery().usage();
    return {.longest = after.longest, .seconds = after.seconds - before, .peak = after.peak};
}

auto first_run_failure() -> std::string {
    const auto wanted = cases();
    NSPipe* const output = [NSPipe pipe];
    NSTask* const task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[ @"[first-run]" ];
    task.standardOutput = output;
    task.standardError = output;
    const dispatch_semaphore_t gone = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask*) {
        dispatch_semaphore_signal(gone);
    };
    const auto heard = [&] {
        constexpr int forming_milliseconds = 120'000;
        constexpr int running_milliseconds = 10'000;
        const auto listened = [output](this const auto& self, std::string told) -> std::pair<std::string, int> {
            pollfd waiting{.fd = output.fileHandleForReading.fileDescriptor, .events = POLLIN, .revents = 0};
            const int answered = poll(&waiting, 1U, told.ends_with(running) ? running_milliseconds : forming_milliseconds);
            NSData* const data = answered > 0 ? output.fileHandleForReading.availableData : [NSData data];
            told.append(static_cast<const char*>(data.bytes), data.length);
            return answered < 0 || data.length > 0U ? self(std::move(told)) : std::pair{std::move(told), answered};
        };
        const auto [said, ready] = listened({});
        const auto silenced = [&] {
            test::material::stall(std::format("silent since {}", said));
            kill(task.processIdentifier, SIGKILL);
            return EXIT_FAILURE;
        };
        const auto ended = [&] {
            return dispatch_semaphore_wait(gone, dispatch_time(DISPATCH_TIME_NOW, running_milliseconds * std::int64_t{NSEC_PER_MSEC})) == 0 ? task.terminationStatus : EXIT_FAILURE;
        };
        const int status = ready == 0 ? silenced() : ended();
        const auto unrun = wanted
                           | std::views::transform(&Case::name)
                           | std::views::filter([&](const std::string& name) { return !said.contains(name + std::string{running}); })
                           | std::views::join_with(std::string_view{", "})
                           | std::ranges::to<std::string>();
        return status == 0 && unrun.empty() ? std::string{} : std::format("status {} after\n{}\nnot run: {}", status, said, unrun);
    };
    return [task launchAndReturnError:nil] ? heard() : std::string{"the process did not start"};
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTROLS]

auto limits_of(const material_parameter& control) -> std::vector<std::optional<double>> {
    auto values = viewed(control.cases, control.case_count) | std::views::transform([](const material_case& choice) static { return double(choice.value); }) | std::ranges::to<std::set<double>>();
    values.insert_range(std::array{double(control.least), double(control.usual_least), double(control.usual_most), double(control.most)}
                        | std::views::filter([](double value) static { return std::isfinite(value); }));
    return values.empty() ? std::vector{std::optional<double>{}} : values | std::ranges::to<std::vector<std::optional<double>>>();
}

auto width_of(const material_parameter& control) -> std::size_t {
    switch (control.scalar) {
    case material_scalar_uint8:
        return sizeof(std::uint8_t);
    case material_scalar_uint16:
        return sizeof(std::uint16_t);
    case material_scalar_float32:
    case material_scalar_uint32:
    case material_scalar_int32:
        return sizeof(std::uint32_t);
    }
    __builtin_verbose_trap("Material tests", "Scalar holds no listed value");
}

auto beyond(const material_parameter& control) -> std::vector<double> {
    constexpr double misread = 1'058'642'330.0;
    const bool real = control.scalar == material_scalar_float32;
    const bool natural = !real && control.scalar != material_scalar_int32;
    const double most = std::ranges::fold_left(viewed(control.cases, control.case_count), double(control.most), [](double held, const material_case& choice) static {
        return std::isfinite(held) ? std::max(held, double(choice.value)) : double(choice.value);
    });
    const std::array wrong = real ? std::array{double(std::nextafter(control.least, -INFINITY)), double(std::nextafter(control.most, INFINITY)), double(NAN)}
                                  : std::array{double(control.least) - 1.0, most + 1.0, most < misread ? misread : double(INFINITY)};
    const double span = std::exp2(8.0 * double(width_of(control)));
    const auto stored = [&](double value) { return real ? !std::isinf(value) : natural ? value > 0.0 && value < span : std::abs(value) < 0.5 * span; };
    return wrong | std::views::filter(stored) | std::ranges::to<std::vector>();
}

auto rewritten(std::vector<Formed> chain, const material_parameter& control, std::optional<double> value) -> std::vector<Formed> {
    const bool real = control.scalar == material_scalar_float32;
    const std::size_t width = width_of(control);
    const auto stated = [&](double number) {
        return real                                      ? std::bit_cast<std::array<std::byte, sizeof(float)>>(static_cast<float>(number))
               : control.scalar == material_scalar_int32 ? std::bit_cast<std::array<std::byte, sizeof(float)>>(static_cast<std::int32_t>(number))
                                                         : std::bit_cast<std::array<std::byte, sizeof(float)>>(static_cast<std::uint32_t>(number));
    };
    const auto turned = [&](std::array<std::byte, sizeof(float)> held) {
        const auto level = std::bit_cast<float>(held);
        return real ? std::bit_cast<std::array<std::byte, sizeof(float)>>(level > 0.5F ? level - 0.4F : level + 0.4F)
                    : std::bit_cast<std::array<std::byte, sizeof(float)>>(std::bit_cast<std::uint32_t>(held) ^ 1U);
    };
    std::ranges::for_each(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
        const auto place = std::span{chain.back().record}.subspan(control.offset + lane * width, width);
        std::array<std::byte, sizeof(float)> held{};
        std::ranges::copy(place, held.begin());
        std::ranges::copy((value ? stated(*value) : turned(held)) | std::views::take(width), place.begin());
    });
    return chain;
}

auto formed_part(std::vector<Formed> chain, const material_stage& stage, std::string_view part) -> std::vector<Formed> {
    auto controls = viewed(stage.parameters, stage.parameter_count) | std::views::filter([part](const material_parameter& control) { return std::string_view{control.path}.starts_with(part); });
    const bool stated = std::ranges::any_of(controls, [&](const material_parameter& control) {
        return std::ranges::any_of(std::span{chain.back().record}.subspan(control.offset, control.lanes * width_of(control)), [](std::byte held) static { return held != std::byte{}; });
    });
    return stated ? chain : std::ranges::fold_left(controls, std::move(chain), [](std::vector<Formed> made, const material_parameter& control) static {
        const double value = control.case_count > 0U ? double(viewed(control.cases, control.case_count).front().value) : std::clamp(0.0, double(control.least), double(control.most));
        return rewritten(std::move(made), control, value);
    });
}

// --- [PICTURES]

auto unindexed(std::string_view path) -> std::string {
    NSString* const whole = test::metal::ns_string(path);
    NSString* const named = [whole stringByReplacingOccurrencesOfString:@R"(\[\d+\])" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0U, whole.length)];
    const auto bytes = [named dataUsingEncoding:NSUTF8StringEncoding];
    return {static_cast<const char*>(bytes.bytes), bytes.length};
}

auto differs(const Baked& first, const Baked& second) -> bool {
    constexpr double step = 1.0e-5;
    return std::ranges::any_of(std::views::zip(first.values, second.values), [](const auto& pair) static {
        const auto [one, other] = pair;
        return std::bit_cast<std::uint32_t>(one) != std::bit_cast<std::uint32_t>(other)
               && !(std::abs(double(one) - double(other)) <= step * std::max({1.0e-2, std::abs(double(one)), std::abs(double(other))}));
    });
}

auto violation(const Baked& picture) -> std::string {
    constexpr float rounding = 1.0e-5F;
    const auto broken = [&](const material_channel& channel) {
        const std::size_t width = picture.region.width;
        const auto value = [&](std::size_t at) { return picture.at(channel.property + at % channel.lanes, at / channel.lanes % width, at / channel.lanes / width); };
        const auto spots = std::views::indices(width * picture.region.height * channel.lanes);
        const auto found = std::ranges::find_if(spots, [&](std::size_t at) { return value(at) < channel.least - rounding || value(at) > channel.most + rounding || !std::isfinite(value(at)); });
        return found == spots.end() ? std::string{} : std::format("{} is {} beyond {} to {}; ", channel.name, value(*found), channel.least, channel.most);
    };
    return bakery().channels()
           | std::views::filter([](const material_channel& channel) static { return channel.property < Baked::lanes; })
           | std::views::transform(broken)
           | std::views::join
           | std::ranges::to<std::string>();
}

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
            const double visible = covered * double(picture.at(material_property_opacity, x, y));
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

auto reflectance(const Baked& picture, std::size_t x, std::size_t y) -> float { return seen(picture, x, y)[1]; }

auto gloss(const Baked& picture, std::size_t x, std::size_t y) -> float { return seen(picture, x, y)[3]; }

auto level(const Baked& picture, std::size_t x, std::size_t y) -> float { return picture.at(material_property_height, x, y); }

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SAFETY]

TEST_CASE("the first small squares of a material end, bare, weathered and sampled", "[.][first-run]") {
    std::ranges::for_each(cases(), [](const Case& tried) static {
        const auto runs = [&](const auto& work) {
            test::metal::report(std::format("{}{}", tried.name, running));
            CHECK(spent(work).seconds > 0.0);
        };
        test::metal::report(std::format("{} forms\n", tried.name));
        const auto program = checked(bakery().program(tried.chain));
        runs([&] { return bakery().bake(tried.chain, first_square); });
        runs([&] { return bakery().bake(tried.chain, first_tile, weather); });
        test::metal::report(std::format("{}{}", tried.name, running));
        const double before = bakery().usage().seconds;
        const auto samples = bakery().sample(tried.chain, std::size_t{first_square.width} * first_square.height);
        CHECK((tried.chain.back().stage == "material_weathering" ? !samples && samples.error().kind == test::metal::Compute_failure::feature : samples && bakery().usage().seconds > before));
    });
}

TEST_CASE("every material ends its first small squares", "[ends][materials]") { REQUIRE(first_run_failure() == ""); }

TEST_CASE("no command holds the screen, whatever the material, its size or its weather", "[native][materials]") {
    constexpr double longest = 0.02;
    constexpr Region slab{.texel = 0x1p-9F, .width = 1100U, .height = 520U};
    const auto cost = [&](const Case& tried, const auto& work) {
        CAPTURE(tried.name);
        const auto used = spent(work);
        CAPTURE(used.seconds, used.longest);
        CHECK(used.seconds > 0.0);
        REQUIRE(used.longest <= longest);
        return used.seconds;
    };
    const auto tried = cases();
    const auto costs = tried | std::views::transform([&](const Case& small) { return cost(small, [&] { return bakery().bake(small.chain, first_square); }); }) | std::ranges::to<std::vector>();
    const Case& costliest = tried[static_cast<std::size_t>(std::ranges::max_element(costs) - costs.begin())];
    const auto grows = [&](const auto& work) {
        const double seconds = cost(costliest, work);
        CHECK(seconds > std::ranges::max(costs));
    };
    grows([&] { return bakery().bake(costliest.chain, slab); });
    grows([&] { return bakery().bake(costliest.chain, slab, weather); });
    grows([&] { return bakery().sample(costliest.chain, std::size_t{slab.width} * slab.height); });
}

// --- [REFUSALS]

TEST_CASE("a listing that differs from its shader library opens none", "[materials]") {
    const auto path = test::metal::companion_library();
    const id<MTLDevice> device = checked(test::metal::default_device());
    NSData* const beside = [NSData dataWithContentsOfFile:test::metal::ns_string(std::filesystem::path{path}.replace_extension("json").native())];
    REQUIRE(beside != nil);
    const auto opens = [&](std::string_view reason, material_status status, const auto& change) {
        NSMutableDictionary* const listing =
            checked(test::metal::present([NSJSONSerialization JSONObjectWithData:beside options:NSJSONReadingMutableContainers error:nil], test::metal::Compute_failure::library, "listing"));
        change(listing);
        NSData* const stated = [NSJSONSerialization dataWithJSONObject:listing options:0U error:nil];
        const material_shaders shaders{.path = path.c_str(), .listing = static_cast<const char*>(stated.bytes), .listing_size = stated.length};
        material_library* made = nullptr;
        const auto given = answer([&](const material_error** error) { return material_library_open(material_interface_digest(), (__bridge void*)device, &shaders, 1U, nullptr, &made, error); });
        const bool opened = made != nullptr;
        material_library_destroy(made);
        CAPTURE(reason, given.message);
        CHECK(given.status == status);
        CHECK(opened == (status == material_status_done));
        CHECK(given.message.contains("specimen_ground") == (status != material_status_done));
    };
    opens("as written", material_status_done, [](NSMutableDictionary*) static {});
    opens("made from other headers", material_status_unsupported, [](NSMutableDictionary* listing) static { listing[@"digest"] = @"absent"; });
    opens("a preset of a control it lacks", material_status_invalid, [](NSMutableDictionary* listing) static {
        NSArray<NSDictionary*>* const stages = listing[@"stages"];
        NSMutableArray<NSDictionary*>* const controls = stages.firstObject[@"parameters"];
        [controls removeLastObject];
    });
}

TEST_CASE("every stage is listed once", "[materials]") {
    const auto listed = bakery().stages();
    std::ranges::for_each(listed, [&](const material_stage& stage) {
        CAPTURE(stage.name);
        CHECK(std::ranges::count(listed, std::string_view{stage.name}, [](const material_stage& other) static { return std::string_view{other.name}; }) == 1);
    });
}

TEST_CASE("a control outside its limits forms no program", "[materials]") {
    std::size_t octaves = 0U;
    std::ranges::for_each(bakery().stages(), [&](const material_stage& stage) {
        const auto controls = viewed(stage.parameters, stage.parameter_count);
        const auto neutral = formed_part(chained(stage, {.stage = stage.name, .record = std::vector<std::byte>(stage.size)}), stage, {});
        std::ranges::for_each(controls, [&](const material_parameter& control) {
            const auto outside = beyond(control);
            octaves += std::string_view{control.path}.ends_with("octaves") && !outside.empty() ? 1U : 0U;
            std::ranges::for_each(outside, [&](double value) {
                const auto chain = rewritten(neutral, control, value);
                const auto nodes = test::material::nodes_of(chain);
                const material_graph graph{.nodes = nodes.data(), .count = nodes.size(), .formed = 0U};
                material_program* made = nullptr;
                const auto given = answer([&](const material_error** error) { return material_program_create(&bakery().library(), &graph, &made, error); });
                const bool formed = made != nullptr;
                material_program_destroy(made);
                CAPTURE(stage.name, control.path, value, given.message);
                CHECK(given.status == material_status_invalid);
                CHECK(given.message.contains(control.path));
                CHECK_FALSE(formed);
            });
        });
    });
    CHECK(octaves > 0U);
}

// --- [PROPERTIES]

TEST_CASE("two threads of one library bake what one thread bakes alone", "[native][gpu][materials]") {
    constexpr std::size_t stages = 8U;
    const auto tried = bakery().stages()
                       | std::views::filter([](const material_stage& stage) static { return stage.preset_count > 0U; })
                       | std::views::take(stages)
                       | std::views::transform([](const material_stage& stage) static { return cases_of(stage).front(); })
                       | std::ranges::to<std::vector>();
    const auto work = [&](const Bakery& from) { return tried | std::views::transform([&](const Case& each) { return from.bake(each.chain, first_square); }) | std::ranges::to<std::vector>(); };
    const auto shared = checked(Bakery::open(std::array{test::metal::companion_library()}));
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
    const auto alone = work(bakery());
    REQUIRE(tried.size() == stages);
    std::ranges::for_each(std::views::indices(stages), [&](std::size_t at) {
        CAPTURE(tried[at].name);
        const auto wanted = checked(alone[at]);
        REQUIRE_FALSE(wanted.values.empty());
        std::ranges::for_each(together, [&](const auto& run) {
            constexpr auto bits = [](float value) static { return std::bit_cast<std::uint32_t>(value); };
            const auto made = checked(run[at]);
            REQUIRE_FALSE(made.values.empty());
            CHECK(std::ranges::equal(made.values, wanted.values, {}, bits, bits));
        });
    });
}

TEST_CASE("a bake holds the same texels at any split and origin", "[native][gpu][materials]") {
    constexpr Region whole{.texel = 0x1p-10F, .width = 160U, .height = 24U};
    constexpr std::uint32_t across = 120U;
    constexpr std::uint32_t down = 7U;
    constexpr Region part{.origin = {across * whole.texel, down * whole.texel}, .texel = whole.texel, .width = whole.width - across, .height = whole.height - down};
    constexpr Region window{.texel = whole.texel, .width = part.width, .height = part.height, .first = {.x = across, .y = down}, .source_width = whole.width, .source_height = whole.height};
    each_case([&](const Case& tried) {
        const auto first = baked(tried.chain, whole);
        const auto second = baked(tried.chain, tried.chain.back().stage == "material_weathering" ? window : part);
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
    each_case([&](const Case& tried) {
        const auto picture = baked(tried.chain, tile);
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

TEST_CASE("a coarse bake is the mean of a fine one", "[native][gpu][materials]") {
    constexpr std::uint32_t block = 8U;
    constexpr Region fine{.texel = 0x1p-11F, .width = 256U, .height = 256U};
    constexpr Region coarse{.texel = fine.texel * block, .width = fine.width / block, .height = fine.height / block, .reduction = block};
    each_case([&](const Case& tried) {
        const auto detail = baked(tried.chain, fine);
        const auto overview = baked(tried.chain, coarse);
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
            return std::pow(double(from.at(material_property_roughness, x, y)), 4.0) + double(from.at(material_property_slope_variance, x, y));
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
    constexpr Region close{.texel = 0x1p-13F, .width = 128U, .height = 128U};
    constexpr std::size_t inner = close.width - 2U;
    each_case([&](const Case& tried) {
        const auto picture = baked(tried.chain, close);
        const auto follows = [&](std::size_t height, std::size_t slope, std::size_t axis) {
            const auto departs = [&](std::size_t at) {
                const auto along = [&](std::size_t property, std::size_t step) { return double(picture.at(property, at % inner + (axis == 0U ? step : 1U), at / inner + (axis == 0U ? 1U : step))); };
                const std::array stated{along(slope + axis, 0U), along(slope + axis, 1U), along(slope + axis, 2U)};
                const double mean = (stated[0] + 4.0 * stated[1] + stated[2]) / 6.0;
                const double measured = (along(height, 2U) - along(height, 0U)) / (2.0 * double(close.texel));
                return !(std::abs(measured - mean) <= 0.02 + 0.1 * std::abs(mean) + std::ranges::max(stated) - std::ranges::min(stated));
            };
            CAPTURE(tried.name, height, axis);
            CHECK(static_cast<std::size_t>(std::ranges::count_if(std::views::indices(inner * inner), departs)) <= inner * inner / 50U);
        };
        follows(material_property_height, material_property_slope, 0U);
        follows(material_property_height, material_property_slope, 1U);
        follows(material_property_coat_height, material_property_coat_slope, 0U);
        follows(material_property_coat_height, material_property_coat_slope, 1U);
    });
}

TEST_CASE("every control stays physical to its limits and changes the picture", "[native][gpu][materials]") {
    constexpr std::array texels{0x1p-9F, 0x1p-6F, 0x1p-12F, 0x1p-4F};
    std::ranges::for_each(bakery().stages(), [&](const material_stage& stage) {
        DYNAMIC_SECTION(stage.name) {
            const auto tried = cases_of(stage);
            REQUIRE_FALSE(tried.empty());
            const auto picture = [&](std::size_t view, const std::vector<Formed>& chain) {
                return baked(chain, {.texel = texels[view / tried.size()], .width = first_square.width, .height = first_square.height});
            };
            const auto plain = std::views::indices(tried.size() * texels.size())
                               | std::views::transform([&](std::size_t view) { return picture(view, tried[view % tried.size()].chain); })
                               | std::ranges::to<std::vector>();
            std::ranges::for_each(std::views::indices(plain.size()), [&](std::size_t view) {
                CAPTURE(tried[view % tried.size()].name, plain[view].region.texel);
                CHECK(violation(plain[view]) == "");
            });
            std::map<std::string, bool> changed;
            std::ranges::for_each(viewed(stage.parameters, stage.parameter_count), [&](const material_parameter& control) {
                const std::string_view path{control.path};
                bool& known = changed[unindexed(path)];
                const auto changes = [&](std::size_t view) {
                    const Case& preset = tried[view % tried.size()];
                    const auto chain = formed_part(preset.chain, stage, path.ends_with(']') ? path : path.substr(0U, path.rfind('.') + 1U));
                    return std::ranges::fold_left(limits_of(control), false, [&](bool held, std::optional<double> value) {
                        const auto made = picture(view, rewritten(chain, control, value));
                        CAPTURE(preset.name, path, value.value_or(NAN), made.region.texel);
                        CHECK(violation(made) == "");
                        return differs(plain[view], made) || held;
                    });
                };
                known = std::ranges::any_of(std::views::indices(known ? 1UZ : plain.size()), changes) || known;
            });
            std::ranges::for_each(changed, [&](const auto& control) {
                CAPTURE(stage.name, control.first);
                CHECK(control.second);
            });
        }
    });
}

TEST_CASE("no two units share an identity", "[native][gpu][materials]") {
    constexpr std::size_t side = 512U;
    constexpr std::size_t smallest = 16U;
    constexpr Region wall{.texel = 0x1p-8F, .width = side, .height = side};
    each_case([&](const Case& tried) {
        const auto picture = baked(tried.chain, wall);
        const auto unit = [&](std::size_t at) {
            const auto half = [&](std::size_t lane) { return static_cast<std::uint32_t>(picture.at(material_property_element + lane, at % side, at / side)); };
            return half(0U) | half(1U) << 16U;
        };
        auto parent = std::views::indices(side * side) | std::ranges::to<std::vector>();
        const auto root = [&parent](this const auto& self, std::size_t at) -> std::size_t {
            parent[at] = parent[parent[at]];
            return parent[at] == at ? at : self(parent[at]);
        };
        const auto joined = [&](std::size_t apart) {
            return std::views::filter([&unit, apart](std::size_t at) { return unit(at) == unit(at + apart); }) | std::views::transform([apart](std::size_t at) { return std::pair{at, at + apart}; });
        };
        const auto join = [&](const auto& pair) { parent[root(pair.first)] = root(pair.second); };
        std::ranges::for_each(std::views::indices(parent.size()) | std::views::filter([](std::size_t at) static { return at % side + 1U < side; }) | joined(1U), join);
        std::ranges::for_each(std::views::indices(parent.size() - side) | joined(side), join);
        std::map<std::size_t, std::size_t> areas;
        std::ranges::for_each(std::views::indices(parent.size()), [&](std::size_t at) { ++areas[root(at)]; });
        std::map<std::uint32_t, std::size_t> places;
        std::ranges::for_each(areas | std::views::filter([](const auto& area) static { return area.second >= smallest; }), [&](const auto& area) { ++places[unit(area.first)]; });
        const auto shared = std::ranges::count_if(places, [](const auto& place) static { return place.second > 1U; });
        CAPTURE(tried.name, places.size());
        CHECK(static_cast<std::size_t>(shared) <= places.size() / 100U);
    });
}

}
