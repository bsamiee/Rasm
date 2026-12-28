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
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "graphics/materials/interface_digest.h"
#include "graphics/scheduling/pace.h"
#include "materials/library.hpp"
#include "metal/compute_harness.hpp"

namespace material {

namespace {

using test::material::answer;
using test::material::Baked;
using test::material::color_and_roughness;
using test::material::Library;
using test::material::Node;
using test::material::Region;
using test::material::span_of;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view running = " runs\n";

constexpr Region first_square{.texel = 0x1p-9F, .width = 32U, .height = 32U};
constexpr Region first_tile{.texel = 0x1p-9F, .width = 32U, .height = 32U, .overlap = 0x1p-6F, .tiles = true};

constexpr Relief_erosion rates{
    .storm = {.drift = {0.0F, 1.0F}, .rain = 0.02F, .film = 0.1F, .fall = 0.002F, .storms = 4.0F},
    .ground = {.travel = 0x1p-5F, .soaking = 1.0F, .repose = 0.6F, .strength = 1.5F, .capacity = 0.1F, .abrasion = 10.0F, .settling = 40.0F}
};

constexpr Relief_sky_view sky{.radius = 0.05F, .slices = 8U, .steps = 16U};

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
    chain.push_back(test::material::node_of(stage, preset, stage.surfaces == 2U ? R"(, "name": "tried", "with": [{"stage": "specimen_ground", "base": "iron"}])" : R"(, "name": "tried")"));
    return chain;
}

auto cases_of(const material_stage& stage) -> std::vector<Case> {
    return span_of(stage.presets, stage.preset_count)
           | std::views::transform([&](const material_preset& preset) { return Case{.name = std::format("{}/{}", stage.name, preset.name), .chain = chained(stage, preset)}; })
           | std::ranges::to<std::vector>();
}

auto specimens() {
    struct Specimen {
        Case preset;
        Region region;
    };

    const auto observe = [](NSDictionary<NSString*, id>* settings, float texel, std::array<float, 2> origin = {}, std::string_view ground = "specimen_ground/mineral") static {
        NSMutableDictionary<NSString*, id>* const named = [settings mutableCopy];
        named[@"name"] = @"tried";
        NSData* const step = [NSJSONSerialization dataWithJSONObject:named options:0U error:nil];
        NSString* const stage = settings[@"stage"];
        auto chain = checked(library().chain(ground));
        chain.push_back({.stage = stage.UTF8String, .text = {static_cast<const char*>(step.bytes), step.length}});
        return Specimen{
            .preset = {.name = [NSString stringWithFormat:@"%@/%@", settings[@"stage"], settings[@"base"]].UTF8String, .chain = std::move(chain)},
            .region = {.origin = origin, .texel = texel, .width = first_square.width, .height = first_square.height, .pace = scheduling_pace_frame}
        };
    };
    const auto varnish = @"checked_varnish";
    const auto paint = @{@"coats" : @[ varnish, varnish, varnish ]};
    const auto birch = @{@"base" : @"lenticels_birch", @"share" : @0.2};
    const auto beech = @{@"base" : @"lenticels_beech", @"share" : @0.2};
    const auto cork = @{@"grit" : beech, @"sand" : birch};
    const auto grog = @{@"base" : @"grog", @"share" : @0.2};
    const auto pinholes = @{@"base" : @"pinholes", @"share" : @0.15, @"running" : @2};
    const auto body = @{@"grit" : grog, @"sand" : @"pebbles"};
    const auto cooling = @{@"base" : @"layered_rust", @"climate" : @{@"temperature" : @268.15}};
    constexpr std::array fingertip{0.041F, 0.060F};
    return std::array {
        observe(@{@"stage" : @"material_fingerprints", @"base" : @"hand"}, 0x1p-13F, fingertip), observe(@{@"stage" : @"material_fingerprints", @"base" : @"hand"}, 0x1p-13F, fingertip, "cast_bronze"),
            observe(@{@"stage" : @"material_pattern_weld", @"base" : @"random"}, 0x1p-13F, fingertip, "cast_bronze"),
            observe(
                @{@"stage" : @"material_paint",
                    @"coats" : @[ varnish ]},
                0x1p-13F,
                fingertip,
                "cast_bronze"),
            observe(
                @{@"stage" : @"material_painted_metal",
                    @"base" : @"peeling_steel",
                    @"paint" : paint,
                    @"age" : @0},
                0x1p-13F,
                fingertip,
                "cast_bronze"),
            observe(@{@"stage" : @"material_painted_metal", @"base" : @"peeling_steel", @"corrosion" : cooling}, 0x1p-9F, {}, "material_alloy/carbon_steel+material_metal_finish/roll_ground"),
            observe(
                @{@"stage" : @"material_painted_metal", @"base" : @"peeling_steel", @"corrosion" : @"bronze_streaks"}, 0x1p-9F, {}, "material_alloy/carbon_steel+material_metal_finish/roll_ground"),
            observe(@{@"stage" : @"material_weld", @"base" : @"stick"}, 0x1p-11F), observe(@{@"stage" : @"material_glazing", @"base" : @"fritted_pane"}, 0x1p-10F, {-0.15F, 0.15F}),
            observe(@{@"stage" : @"material_sheeting", @"base" : @"clear_tape"}, 0x1p-10F, {0.04F, 0.04F}),
            observe(@{@"stage" : @"material_composite", @"base" : @"twill_carbon", @"cloth" : @"brocade"}, 0x1p-8F),
            observe(@{@"stage" : @"material_hide", @"base" : @"calf", @"folds" : @"crushed"}, 0x1p-11F),
            observe(
                @{@"stage" : @"material_embossing",
                    @"base" : @"grained",
                    @"with" : @[ @{@"stage" : @"material_hide", @"base" : @"haircell", @"folds" : @"crushed"} ]},
                0x1p-11F,
                {},
                "material_hide/calf"),
            observe(@{@"stage" : @"material_granules", @"base" : @"sports_floor", @"bed" : @"crushed"}, 0x1p-11F),
            observe(
                @{@"stage" : @"material_embossing",
                    @"base" : @"grained",
                    @"with" : @[ @{@"stage" : @"material_hide", @"base" : @"haircell", @"folds" : @"crushed"} ]},
                0x1p-11F,
                {},
                "material_granules/sports_floor"),
            observe(@{@"stage" : @"material_acoustic_tile", @"base" : @"fissured", @"body" : body, @"pinholes" : pinholes}, 0x1p-12F, {0.15F, 0.15F}),
            observe(
                @{@"stage" : @"material_ceramic_glazing",
                    @"base" : @"clear",
                    @"glazes" : @[
                        @{@"glaze" : @{@"base" : @"clear", @"pinholes" : @"fired_pores"}}
                    ]},
                0x1p-12F,
                {0.03F, 0.03F},
                "material_fired_clay/wall_tile"),
            observe(
                @{@"stage" : @"material_pointing",
                    @"base" : @"sanded",
                    @"mortar" : @{@"grit" : @{@"base" : @"pebbles", @"running" : @2.5}}},
                0x1p-12F,
                {},
                "material_units/wall_tile"),
            observe(
                @{@"stage" : @"material_zoning",
                    @"base" : @"flowstone",
                    @"closing" : @0.25},
                0x1p-9F,
                {},
                "material_solid/agate"),
            observe(
                @{@"stage" : @"material_weathering",
                    @"base" : @"exposed_ground",
                    @"weather" : @{@"ground" : @{@"travel" : @(rates.ground.travel)}}},
                0x1p-9F),
            observe(
                @{@"stage" : @"material_bark",
                    @"base" : @"oak",
                    @"cork" : cork,
                    @"rough" : @{@"skin" : cork}},
                0x1p-11F,
                {},
                "material_sawing/quarter"),
            observe(
                @{@"stage" : @"material_growth",
                    @"base" : @"moss",
                    @"lifetime" : @0.5},
                0x1p-11F,
                {},
                "material_sawing/quarter+material_bark/oak"),
            observe(
                @{
                    @"stage" : @"material_panel",
                    @"base" : @"oak_veneered",
                    @"sanding" : @{@"depth" : @0.0004, @"unevenness" : @{@"amplitude" : @0.0002, @"wavelength" : @0.003, @"finest" : @0.001, @"hurst" : @0.9}, @"edge" : @0.0005, @"reach" : @0.003},
                    @"damp" : @{@"reach" : @0.004, @"swelling" : @0.12, @"parting" : @2, @"blister" : @0.001}
                },
                0x1p-12F,
                {},
                "material_units/wall_tile"),
            observe(@{@"stage" : @"material_panel", @"base" : @"oriented_swollen"}, 0x1p-9F, {}, "material_units/wall_tile"),
            observe(
                @{@"stage" : @"material_culm",
                    @"base" : @"weathered",
                    @"splitting" : @1,
                    @"nodes" : @{@"base" : @"branching", @"spacing" : @0.05}},
                0x1p-8F,
                {},
                "material_poles/fence"),
            observe(
                @{@"stage" : @"material_lashing",
                    @"base" : @"crossed_twine",
                    @"spacing" : @0.04},
                0x1p-10F,
                {},
                "material_poles/fence"),
            observe(@{@"stage" : @"material_pointing", @"base" : @"floor_dirt", @"joint" : @"concave"}, 0x1p-13F, {}, "material_units/plank_floor+material_sawing/plain+material_log/oak")
    };
}

auto cases() -> std::vector<Case> { return library().stages() | std::views::transform(cases_of) | std::views::join | std::ranges::to<std::vector>(); }

auto each_case(std::invocable<const Case&, material_program&> auto check) -> void {
    std::ranges::for_each(library().stages(), [&](const material_stage& stage) {
        DYNAMIC_SECTION(stage.name) {
            std::ranges::for_each(cases_of(stage), [&](const Case& tried) { check(tried, *checked(library().program(tried.chain))); });
        }
    });
}

auto baked(material_program& program, Region region) -> Baked { return checked(test::material::bake(program, region)); }

auto spent(const auto& work) -> material_usage {
    const double before = library().usage().seconds;
    checked(work().transform([](const auto&) static {}));
    const auto after = library().usage();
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
            const auto report = said.ends_with(running) ? test::material::note_stall : test::metal::report;
            report(std::format("silent since {}", said));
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

struct Holder {
    std::string place;
    std::reference_wrapper<const material_stage> type;
};

struct Spot {
    std::string path;
    std::reference_wrapper<const material_parameter> control;
    std::vector<Holder> holders{};
};

auto record_of(std::string_view name) -> const material_stage& {
    const auto listed = library().records();
    const auto found = std::ranges::find(listed, name, [](const material_stage& held) static { return std::string_view{held.name}; });
    REQUIRE(found != listed.end());
    return *found;
}

auto spots_of(const material_stage& type, const std::string& path = {}, const std::vector<Holder>& holders = {}) -> std::vector<Spot> {
    return span_of(type.parameters, type.parameter_count)
           | std::views::transform([&](const material_parameter& control) {
                 const bool rows = control.kind == material_parameter_kind_rows;
                 const bool set = control.kind == material_parameter_kind_number || control.kind == material_parameter_kind_color || control.kind == material_parameter_kind_choice;
                 const auto place = std::format("{}{}{}", path, control.name, rows || control.count > 0U ? "[0]" : "");
                 const auto inside = [&] {
                     const auto& part = record_of(control.part);
                     auto around = holders;
                     around.push_back({.place = place, .type = part});
                     return spots_of(part, place + ".", around);
                 };
                 return (control.flags & material_parameter_flags_supplied) != 0U ? std::vector<Spot>{}
                        : rows || control.kind == material_parameter_kind_part    ? inside()
                        : set                                                     ? std::vector{Spot{.path = place, .control = control, .holders = holders}}
                                                                                  : std::vector<Spot>{};
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto limits_of(const material_parameter& control) -> std::set<double> {
    const std::array bounds{control.least, control.usual_least, control.usual_most, control.most};
    const auto values =
        control.case_count > 0U
            ? span_of(control.cases, control.case_count) | std::views::transform([](const material_case& choice) static { return double(choice.value); }) | std::ranges::to<std::set<double>>()
            : bounds | std::views::filter([](double value) static { return std::isfinite(value); }) | std::ranges::to<std::set<double>>();
    return values.empty() ? std::set{-0.6, 0.3} : values;
}

auto beyond(const material_parameter& control) -> std::vector<double> {
    const bool real = control.scalar == parameter_scalar_float32;
    const auto limits = limits_of(control);
    const bool chosen = control.case_count > 0U;
    const double least = chosen ? *limits.begin() : control.least;
    const double most = chosen ? 2.0 * *limits.rbegin() : control.most;
    return real ? std::vector{double(std::nextafter(static_cast<float>(least), -INFINITY)), double(std::nextafter(static_cast<float>(most), INFINITY)), double(NAN)}
                : std::vector{least - 1.0, most + 1.0, least + 0.5, double(NAN)};
}

auto steps_of(std::string_view path) -> std::vector<std::string> {
    constexpr auto divides = [](char letter) static { return std::string_view{".[]"}.contains(letter); };
    return path
           | std::views::chunk_by([](char one, char next) static { return divides(one) == divides(next); })
           | std::views::filter([](const auto& part) static { return !divides(part.front()); })
           | std::views::transform([](const auto& part) static { return part | std::ranges::to<std::string>(); })
           | std::ranges::to<std::vector>();
}

auto lives(const material_stage& type, const void* record, std::span<const std::string> steps) -> bool {
    const auto parameters = span_of(type.parameters, type.parameter_count);
    const auto control = std::ranges::find(parameters, steps.front(), [](const material_parameter& held) static { return std::string_view{held.name}; });
    REQUIRE(control != parameters.end());
    const auto bytes = span_of(static_cast<const std::byte*>(record), type.size).subspan(control->offset);
    const bool rows = control->kind == material_parameter_kind_rows;
    const auto rest = steps.subspan(rows || control->count > 0U ? 2U : 1U);
    const auto first = [&] {
        std::array<std::byte, sizeof(void*)> held{};
        std::ranges::copy(bytes.first(held.size()), held.begin());
        return std::bit_cast<const void*>(held);
    };
    const auto inner = [&](const void* part) { return part != nullptr && lives(record_of(control->part), part, rest); };
    return rest.empty() ? std::ranges::any_of(bytes.first(std::size_t{control->lanes} * parameter_scalar_size(control->scalar)), [](std::byte byte) static { return byte != std::byte{}; })
                        : inner(rows ? first() : bytes.data());
}

auto stated(const material_design& design, std::string_view path) -> id _Nullable {
    const std::string_view text{material_design_text_read(&design)};
    NSDictionary* const whole = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:text.data() length:text.size()] options:0U error:nil];
    NSArray<NSDictionary*>* const formed = whole[@"formed"];
    const auto tried = [formed indexOfObjectPassingTest:^BOOL(NSDictionary* stage, NSUInteger, BOOL*) {
        return [stage[@"name"] isEqual:@"tried"];
    }];
    return std::ranges::fold_left(steps_of(path), static_cast<id>(formed[tried]), [](id held, const std::string& step) static -> id {
        NSString* const word = test::metal::ns_string(step);
        const auto entry = [&] {
            NSArray* const rows = held;
            const auto index = static_cast<NSUInteger>(word.integerValue);
            return index < rows.count ? rows[index] : nil;
        };
        return [held isKindOfClass:NSArray.class] ? entry() : [held isKindOfClass:NSDictionary.class] ? held[word] : nil;
    });
}

auto idle(id _Nullable value) -> bool {
    const auto every = [](NSArray* rows) static {
        return [rows indexOfObjectPassingTest:^BOOL(id row, NSUInteger, BOOL*) {
            return !idle(row);
        }] == NSNotFound;
    };
    return [value isKindOfClass:NSNumber.class]       ? std::is_eq(static_cast<NSNumber*>(value).doubleValue <=> 0.0)
           : [value isKindOfClass:NSArray.class]      ? every(value)
           : [value isKindOfClass:NSDictionary.class] ? every(static_cast<NSDictionary*>(value).allValues)
                                                      : true;
}

auto rewritten(const material_design& design, const Spot& spot, double value) -> std::shared_ptr<material_design> {
    const auto place = "tried." + spot.path;
    const std::vector<double> lanes(spot.control.get().lanes, value);
    return checked(test::material::edited(design, std::array{material_edit{.place = place.c_str(), .value = lanes.data(), .count = lanes.size(), .kind = material_edit_kind_lanes}}));
}

auto formed_part(std::shared_ptr<material_design> design, const material_stage& stage, const Spot& spot, std::size_t variation = 0U) -> std::shared_ptr<material_design> {
    const auto steps = steps_of(spot.path);
    const auto showing = [&](const material_stage& type, std::size_t used) {
        const auto presets = span_of(type.presets, type.preset_count);
        const auto found = std::ranges::find_if(presets, [&](const material_preset& preset) { return lives(type, preset.node->record, std::span{steps}.subspan(used)); });
        return found != presets.end() ? std::optional<const material_preset&>{*found} : std::nullopt;
    };
    const auto stand = [](const material_design& held, const std::string& place, const material_preset& preset) static {
        const auto text = std::format(R"({{"base": "{}"}})", preset.name);
        return checked(test::material::edited(held, std::array{material_edit{.place = place.c_str(), .value = text.data(), .count = text.size(), .kind = material_edit_kind_text}}));
    };
    const auto fill = [&](std::shared_ptr<material_design> held, const Holder& holder) {
        const auto& type = holder.type.get();
        const auto presets = span_of(type.presets, type.preset_count);
        const auto live = variation >= 2U ? showing(type, steps_of(holder.place).size()) : std::nullopt;
        const bool fresh = !presets.empty() && (variation == 1U || idle(stated(*held, holder.place)));
        return live ? stand(*held, "tried." + holder.place, *live) : fresh ? stand(*held, "tried." + holder.place, presets[variation % presets.size()]) : std::move(held);
    };
    const auto whole = variation == 3U ? showing(stage, 0U) : std::nullopt;
    auto formed = whole ? stand(*design, "tried", *whole) : std::ranges::fold_left(spot.holders, std::move(design), fill);
    const auto adjacent = [&](const Spot& other) {
        const auto& control = other.control.get();
        const bool setting = control.scalar == parameter_scalar_float32 || (control.case_count == 0U && std::is_eq(control.least <=> 0.0) && std::is_eq(control.most <=> 1.0));
        return control.lanes == 1U && control.count == 0U && setting && spot.path.starts_with(other.path.substr(0U, other.path.rfind('.') + 1U)) && control.usual_least < control.usual_most
               && idle(stated(*formed, other.path));
    };
    const auto active = [&](const Spot& other) {
        const auto& control = other.control.get();
        const auto scale = control.unit == parameter_unit_meter ? double(stage.width) : 1.0;
        const auto low = std::clamp(-scale, control.usual_least, control.usual_most);
        const auto high = std::clamp(scale, control.usual_least, control.usual_most);
        return control.scalar == parameter_scalar_float32 ? std::lerp(low, high, variation == 1U ? 0.25 : 0.75) : 1.0;
    };
    const auto idle_spots = variation == 1U || variation == 2U ? spots_of(stage) | std::views::filter(adjacent) | std::ranges::to<std::vector>() : std::vector<Spot>{};
    return std::ranges::fold_left(idle_spots, std::move(formed), [&](const std::shared_ptr<material_design>& held, const Spot& other) { return rewritten(*held, other, active(other)); });
}

// --- [PICTURES]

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
    return library().channels()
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

TEST_CASE("the first small squares of a material end, bare, weathered and sampled", "[.][first-run]") {
    std::ranges::for_each(cases(), [](const Case& tried) static {
        const auto runs = [&](const auto& work) {
            test::metal::report(std::format("{}{}", tried.name, running));
            CHECK(spent(work).seconds > 0.0);
        };
        test::metal::report(std::format("{} forms\n", tried.name));
        const auto program = checked(library().program(tried.chain));
        runs([&] { return test::material::bake(*program, first_square); });
        runs([&] { return test::material::bake(*program, first_tile, weather); });
        test::metal::report(std::format("{}{}", tried.name, running));
        const double before = library().usage().seconds;
        const auto samples = test::material::sample(*program, std::size_t{first_square.width} * first_square.height);
        CHECK((tried.chain.back().stage == "material_weathering" ? !samples && samples.error().kind == test::metal::Compute_failure::feature : samples && library().usage().seconds > before));
    });
}

TEST_CASE("every material ends its first small squares", "[native][ends][materials]") { REQUIRE(first_run_failure() == ""); }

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
    const auto costs = tried
                       | std::views::transform([&](const Case& small) { return cost(small, [&] { return test::material::bake(*checked(library().program(small.chain)), first_square); }); })
                       | std::ranges::to<std::vector>();
    const Case& costliest = tried[static_cast<std::size_t>(std::ranges::max_element(costs) - costs.begin())];
    const auto program = checked(library().program(costliest.chain));
    const auto grows = [&](const auto& work) {
        const double seconds = cost(costliest, work);
        CHECK(seconds > std::ranges::max(costs));
    };
    grows([&] { return test::material::bake(*program, slab); });
    grows([&] { return test::material::bake(*program, slab, weather); });
    grows([&] { return test::material::sample(*program, std::size_t{slab.width} * slab.height); });
}

// --- [REFUSALS]

TEST_CASE("a listing that differs from its shader library opens none", "[refusals][materials]") {
    const auto path = test::metal::companion_library();
    const id<MTLDevice> device = checked(test::metal::default_device());
    const id<MTL4CommandQueue> queue = checked(test::metal::present([device newMTL4CommandQueue], test::metal::Compute_failure::queue, "Cannot create MTL4CommandQueue"));
    NSData* const beside = [NSData dataWithContentsOfFile:test::metal::ns_string(std::filesystem::path{path}.replace_extension("json").native())];
    REQUIRE(beside != nil);
    const auto opens = [&](std::string_view reason, material_status status, const auto& change) {
        NSMutableDictionary* const listing =
            checked(test::metal::present([NSJSONSerialization JSONObjectWithData:beside options:NSJSONReadingMutableContainers error:nil], test::metal::Compute_failure::library, "listing"));
        change(listing);
        NSData* const stated = [NSJSONSerialization dataWithJSONObject:listing options:0U error:nil];
        const material_shaders shaders{.path = path.c_str(), .listing = static_cast<const char*>(stated.bytes), .listing_size = stated.length};
        material_library* made = nullptr;
        const auto given = answer([&](const material_error** error) { return material_library_open(materials_interface_digest, (__bridge void*)queue, &shaders, 1U, nullptr, &made, error); });
        const bool opened = made != nullptr;
        material_library_destroy(made);
        CAPTURE(reason, given.message);
        CHECK(given.status == status);
        CHECK(opened == (status == material_status_done));
        CHECK(given.message.empty() == opened);
    };
    opens("as written", material_status_done, [](NSMutableDictionary*) static {});
    opens("made from other headers", material_status_unsupported, [](NSMutableDictionary* listing) static { listing[@"digest"] = @"absent"; });
    opens("a control beyond the end of its record", material_status_invalid, [](NSMutableDictionary* listing) static {
        NSArray<NSDictionary*>* const records = listing[@"records"];
        const auto ground = [records indexOfObjectPassingTest:^BOOL(NSDictionary* record, NSUInteger, BOOL*) {
            return [record[@"name"] isEqualToString:@"specimen_ground"];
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

TEST_CASE("a control outside its limits forms no program", "[refusals][materials]") {
    std::size_t octaves = 0U;
    std::ranges::for_each(library().stages(), [&](const material_stage& stage) {
        REQUIRE(stage.preset_count > 0U);
        const auto example = checked(library().design(chained(stage, *stage.presets)));
        std::ranges::for_each(spots_of(stage), [&](const Spot& spot) {
            const auto neutral = formed_part(example, stage, spot);
            const auto place = "tried." + spot.path;
            octaves += std::string_view{spot.path}.ends_with("octaves") ? 1U : 0U;
            std::ranges::for_each(beyond(spot.control), [&](double value) {
                const std::vector<double> lanes(spot.control.get().lanes, value);
                const material_edit edit{.place = place.c_str(), .value = lanes.data(), .count = lanes.size(), .kind = material_edit_kind_lanes};
                material_design* made = nullptr;
                const auto given = answer([&](const material_error** error) { return material_design_edit(neutral.get(), &edit, 1U, &made, error); });
                const bool formed = made != nullptr;
                material_design_destroy(made);
                CAPTURE(stage.name, spot.path, value, given.message);
                CHECK(given.status == material_status_invalid);
                CHECK(given.message.contains(spot.control.get().name));
                CHECK_FALSE(formed);
            });
        });
    });
    CHECK(octaves > 0U);
}

// --- [PROPERTIES]

TEST_CASE("two threads of one library bake what one thread bakes alone", "[native][gpu][materials]") {
    constexpr std::size_t stages = 8U;
    const auto tried = library().stages()
                       | std::views::filter([](const material_stage& stage) static { return stage.preset_count > 0U; })
                       | std::views::take(stages)
                       | std::views::transform([](const material_stage& stage) static { return cases_of(stage).front(); })
                       | std::ranges::to<std::vector>();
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
    each_case([&](const Case& tried, material_program& program) {
        const auto first = baked(program, whole);
        const auto second = baked(program, tried.chain.back().stage == "material_weathering" ? window : part);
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

TEST_CASE("closing a ground that already repeats changes nothing", "[native][gpu][materials]") {
    constexpr std::size_t side = 256U;
    const auto program = checked(library().program(checked(library().chain("specimen_ground/mineral+material_weathering/wall_rain"))));
    const auto wall = [&](float overlap) { return baked(*program, {.texel = 0x1p-8F, .width = side, .height = side, .overlap = overlap, .tiles = true}); };
    const auto open = wall(0.0F);
    const auto closed = wall(0.125F);
    std::ranges::for_each(std::array{material_property_height, material_property_specular_roughness, material_property_water, material_property_washed}, [&](std::size_t property) {
        const auto read = [&](const Baked& from) {
            return std::views::indices(side * side) | std::views::transform([&](std::size_t at) { return double(from.at(property, at % side, at / side)); }) | std::ranges::to<std::vector>();
        };
        const auto wanted = read(open);
        const auto [least, most] = std::ranges::minmax(wanted);
        const auto moved =
            std::ranges::fold_left(std::views::zip(read(closed), wanted), 0.0, [](double held, const auto& pair) static { return std::max(held, std::abs(std::get<0>(pair) - std::get<1>(pair))); });
        CAPTURE(property);
        CHECK(moved <= 0.01 * (most - least));
    });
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

TEST_CASE("every control stays physical to its limits and changes the picture", "[native][gpu][sweep][materials]") {
    constexpr std::array texels{0x1p-9F, 0x1p-6F, 0x1p-12F, 0x1p-4F};
    const auto worn = checked(library().chain("specimen_ground/abraded"));
    std::ranges::for_each(library().stages(), [&](const material_stage& stage) {
        DYNAMIC_SECTION(stage.name) {
            const auto tried = cases_of(stage);
            REQUIRE_FALSE(tried.empty());
            const std::string_view name{stage.name};
            const bool panel = name == "material_panel" || name == "material_composite";
            const bool joint = name == "material_pointing" || name == "material_bevel";
            const bool mill = name == "material_mail" || name == "material_profile" || name == "material_mesh";
            const bool timber = name == "material_charring" || name == "material_greying" || name == "material_oiling";
            const std::string_view support = name == "material_zoning" || name == "material_inclusions" || name == "material_clefts" ? "material_solid/agate"
                                             : joint                                                                                 ? "material_units/wall_tile"
                                             : name == "material_frost_damage"                                                       ? "specimen_ground/soaked"
                                             : name == "material_dressing"                                                           ? "material_units/ashlar+material_granite/rosa_porrino"
                                             : name == "material_tension"                                                            ? "material_sheeting/stretch_wrap"
                                             : panel                                                                                 ? "material_sawing/panel_edge"
                                             : timber                                                                                ? "material_log/oak"
                                                                                                                                     : "";
            const std::string_view finish = name == "material_sawing" || name == "material_register" ? "material_log/oak"
                                            : name == "material_flow" || name == "material_slabs"    ? "material_veined/carrara"
                                            : mill                                                   ? "satin_copper"
                                                                                                     : "";
            const auto under = support.empty() ? std::vector<Node>{} : checked(library().chain(support));
            const auto over = finish.empty() ? std::vector<Node>{} : checked(library().chain(finish));
            struct View {
                std::reference_wrapper<const Case> preset;
                Region region;
                std::span<const Node> ground{};
                std::span<const Node> finish{};
                std::size_t variation{};
            };
            const auto detail = [&](const Case& preset, float texel, float inset, std::size_t variation, bool edge, bool finished) {
                const auto& ground = variation == 3U && under.empty() ? worn : under;
                const Region area{.origin = {inset, inset}, .texel = texel, .width = first_square.width, .height = first_square.height, .pace = scheduling_pace_frame};
                return View{
                    .preset = preset,
                    .region = area,
                    .ground = !panel || edge ? std::span{ground} : std::span<const Node>{},
                    .finish = !mill || finished ? std::span{over} : std::span<const Node>{},
                    .variation = variation
                };
            };
            const auto scales = std::views::indices(texels.size() * tried.size()) | std::views::transform([&](std::size_t index) {
                const auto scale = index / tried.size();
                return detail(tried[index % tried.size()], texels[scale], 0.0F, 0UZ, scale % 2U == 0U, false);
            });
            const std::array details{0x1p-14F, stage.width / float(first_square.width), 0x1p-11F, 0x1p-12F, 0x1p-14F};
            const auto close = std::views::indices(details.size()) | std::views::transform([&](std::size_t index) {
                const float center = index == 2U || index == 3U ? 0.5F * stage.width : 0.0F;
                const float inset = center - 0.5F * details[index] * float(first_square.width);
                return detail(tried[index == 3U ? 0UZ : index % tried.size()], details[index], inset, index, index / tried.size() % 2U == 0U, true);
            });
            [[clang::no_destroy]] static const auto samples = specimens();
            const auto composed = samples
                                  | std::views::filter([&](const auto& sample) { return sample.preset.chain.back().stage == name; })
                                  | std::views::transform([](const auto& sample) static { return View{.preset = sample.preset, .region = sample.region}; });
            const auto views = std::views::concat(scales, close, composed) | std::ranges::to<std::vector>();
            const auto laid = [](const View& view) static {
                auto chain = view.preset.get().chain;
                std::ranges::copy(view.ground, chain.begin());
                chain.append_range(view.finish);
                return checked(library().design(chain));
            };
            const auto picture = [](const View& view, const material_design& design) static { return baked(*checked(test::material::compiled(design)), view.region); };
            const auto designs = views | std::views::transform(laid) | std::ranges::to<std::vector>();
            const auto plain = std::views::indices(scales.size()) | std::views::transform([&](std::size_t index) { return picture(views[index], *designs[index]); }) | std::ranges::to<std::vector>();
            std::ranges::for_each(std::views::indices(plain.size()), [&](std::size_t index) {
                CAPTURE(views[index].preset.get().name, plain[index].region.texel);
                CHECK(violation(plain[index]) == "");
            });
            struct Baseline {
                std::string text;
                Baked picture;
            };
            std::vector<Baseline> active(views.size());
            const auto original = [&](std::size_t index, const material_design& design) -> const Baked& {
                const auto& view = views[index];
                const std::string_view text{material_design_text_read(&design)};
                auto& part = active[index];
                const auto formed = [&] -> const Baked& {
                    part = {.text = std::string{text}, .picture = picture(view, design)};
                    CAPTURE(view.preset.get().name, view.region.texel);
                    CHECK(violation(part.picture) == "");
                    return part.picture;
                };
                return index < plain.size() && text == material_design_text_read(designs[index].get()) ? plain[index] : text == part.text ? part.picture : formed();
            };
            std::map<std::string, bool> changed;
            std::ranges::for_each(spots_of(stage), [&](const Spot& spot) {
                bool& known = changed[spot.path];
                const auto changes = [&](std::size_t index) {
                    const auto& view = views[index];
                    const auto design = formed_part(designs[index], stage, spot, view.variation);
                    const auto& baseline = original(index, *design);
                    return std::ranges::fold_left(limits_of(spot.control), false, [&](bool held, double value) {
                        const auto candidate = rewritten(*design, spot, value);
                        const auto changed_picture = [&](const Baked& made) {
                            CAPTURE(view.preset.get().name, spot.path, value, made.region.texel);
                            CHECK(violation(made) == "");
                            return differs(baseline, made) || held;
                        };
                        return material_design_changes_read(candidate.get(), design.get(), nullptr, 0U) == 0U ? changed_picture(baseline) : changed_picture(picture(view, *candidate));
                    });
                };
                known = std::ranges::any_of(std::views::indices(active.size()), changes);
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
