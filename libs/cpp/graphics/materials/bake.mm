#include "bake.h"

#import <Metal/MTL4ComputeCommandEncoder.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLTexture.h>
#include <simd/simd.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <deque>
#include <functional>
#include <iterator>
#include <limits>
#include <ranges>

#include "baking/delivery.hpp"
#include "baking/domain.hpp"
#include "baking/memory.hpp"
#include "baking/placement.hpp"
#include "baking/seams.hpp"
#include "baking/stages.hpp"
#include "baking/surveys.hpp"
#include "baking/windows.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/transients.hpp"
#include "library.hpp"

using data::outcomes::each;
using graphics::materials::Baked_maps;
using graphics::materials::borrowed;
using graphics::materials::Delivery;
using graphics::materials::Domain;
using graphics::materials::Environment;
using graphics::materials::independent;
using graphics::materials::Memory_plan;
using graphics::materials::Node;
using graphics::materials::Output;
using graphics::materials::parts_of;
using graphics::materials::pixel_type;
using graphics::materials::Program;
using graphics::materials::Recorder;
using graphics::materials::Relief_survey;
using graphics::materials::Seams;
using graphics::materials::Stages;
using graphics::materials::Surveys;
using graphics::materials::Texels;
using graphics::materials::Tile;
using graphics::materials::tiles_in;
using graphics::materials::weathering_stage;
using graphics::materials::Window;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Schedule;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_memory = 0.25F;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Step_kind : std::uint8_t { work, expansion, end };

struct Step {
    Step_kind kind{Step_kind::work};
    std::function<void()> run;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::predicate Remains, std::invocable Advance>
auto repeated(Remains remains, Advance advance) -> std::expected<void, Failure> {
    std::expected<void, Failure> outcome{};
    while (outcome && std::invoke(remains)) {
        outcome = std::invoke(advance);
    }
    return outcome;
}

auto request_of(const material_window& window) -> std::vector<std::byte> {
    auto stated = std::as_bytes(viewed(window.planes, window.plane_count)) | std::ranges::to<std::vector>();
    stated.append_range(bytes(std::array{std::bit_cast<std::uint64_t>(window.rows), window.row_mask, std::uint64_t{window.first.x}, std::uint64_t{window.first.y}, std::uint64_t{window.reduction}}));
    return stated;
}

}

struct material_raster {
    material_raster(std::shared_ptr<const Program> stated, const material_domain& over, const material_environment& around, float share, scheduling_pace paced, float width = 0.0F)
        : domain{.bounds = over, .footprint = width},
          environment{around},
          recorder{.domain = domain, .storing = {.device = stated->library->device()}},
          pace{paced},
          budget{static_cast<double>(share > 0.0F ? share : usual_memory) * static_cast<double>(graphics::materials::available(recorder.storing.device))} {
        stages.open(std::move(stated));
        surveys.plan(*stages.program);
        resize(1U);
    }

    material_raster(material_raster&&) = delete;

    Domain domain;
    Environment environment;
    Recorder recorder;
    scheduling_pace pace;
    double budget;
    Surveys surveys{.recorder = recorder, .environment = environment};
    Stages stages{recorder, environment, surveys};
    Seams seams{stages};
    Delivery delivery{seams};
    Memory_plan plan{};
    std::vector<id<MTLTexture>> supplied{
        std::views::concat(environment.samples(), std::array{borrowed(domain.bounds.positions), borrowed(domain.bounds.charts), borrowed(environment.given.regions)})
        | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
        | std::ranges::to<std::vector<id<MTLTexture>>>()
    };
    std::vector<std::byte> request{};
    std::deque<Step> steps{};
    double parts_done{};
    double parts_queued{};
    double steps_done{};

    auto count() const -> std::size_t { return stages.program->surfaces.nodes.size(); }

    // --- [STEPS]

    auto prepend(std::vector<Step> added) -> void { steps.insert(steps.begin(), std::make_move_iterator(added.begin()), std::make_move_iterator(added.end())); }

    auto window_steps(const Window& window, std::size_t surface, const std::function<void(const Window&)>& work) -> std::vector<Step> {
        constexpr Texels largest{.x = 4096, .y = 4096};
        return parts_of(window, plan.part) | std::views::transform([&](const Window& part) {
            return Step{.kind = Step_kind::expansion, .run = [=, this] {
                            auto made = measuring_steps(part, surface);
                            made.append_range(parts_of(part, largest) | std::views::transform([&](const Window& piece) { return Step{.run = std::bind_front(work, piece)}; }));
                            prepend(std::move(made));
                        }};
        }) | std::ranges::to<std::vector>();
    }

    auto survey_steps(std::size_t index, const Window& need) -> std::vector<Step> {
        const auto over = surveys.window_over(surveys.held[index], need);
        const auto source = surveys.held[index].source;
        std::vector<Step> made{};
        made.push_back({.run = [=, this] {
            stages.forget_controls();
            surveys.begin(index, over);
        }});
        made.append_range(window_steps(over, source, [=, this](const Window& part) { delivery.form(Output{surveys.planes_of(index)}, over.first, part, source); }));
        made.push_back({.run = [=, this] { surveys.finish(index, over, need); }});
        return made;
    }

    auto measuring_steps(const Window& window, std::size_t surface) -> std::vector<Step> {
        const auto needs = surveys.needs_of(*stages.program, window, surface);
        return needs
               | std::views::filter([&](const auto& entry) { return !surveys.covers(surveys.held[entry.first], entry.second); })
               | std::views::transform([&](const auto& entry) { return survey_steps(entry.first, entry.second); })
               | std::views::join
               | std::ranges::to<std::vector>();
    }

    auto preparing_steps() -> std::vector<Step> {
        std::vector<Step> made{};
        const auto added = [&](bool due, std::function<void()> run) { made.insert(made.end(), due ? 1U : 0U, Step{.run = std::move(run)}); };
        added(!stages.placement, [this] { stages.placement = graphics::materials::place(recorder, environment); });
        const auto cuts = seams.found ? std::array<metal_grid_origin, 2U>{} : seams.extents();
        std::ranges::for_each(std::views::indices(std::uint32_t{cuts.size()}), [&](std::uint32_t axis) { added(cuts[axis].x > 0U, [=, this] { seams.find(axis, cuts[axis]); }); });
        made.push_back({.kind = Step_kind::expansion, .run = [this] { seams.found = surveys.measured = true; }});
        std::ranges::for_each(std::views::indices(surveys.held.size()), [&](std::size_t index) {
            const auto& survey = surveys.held[index];
            made.append_range(surveys.whole(survey) && !surveys.covers(survey, domain.all()) ? survey_steps(index, domain.all()) : std::vector<Step>{});
        });
        return made;
    }

    auto queue(const Window& window, const std::function<void(const Window&)>& work, std::vector<Step> closing = {}) -> void {
        const auto ended = [this] {
            steps.push_back({.kind = Step_kind::end, .run = [this] {
                                 parts_done += 1.0;
                                 steps_done = 0.0;
                             }});
        };
        steps.assign_range(preparing_steps());
        ended();
        const auto pieces = window_steps(window, count(), work);
        std::ranges::for_each(pieces, [&](const Step& piece) {
            steps.push_back(piece);
            ended();
        });
        steps.append_range(closing);
        ended();
        parts_done = 0.0;
        steps_done = 0.0;
        parts_queued = static_cast<double>(pieces.size()) + 2.0;
    }

    auto next() -> std::expected<void, Failure> {
        bool worked = false;
        return repeated([&] { return !steps.empty() && (!worked || steps.front().kind == Step_kind::end); },
            [&] {
                const auto step = std::move(steps.front());
                steps.pop_front();
                const bool works = step.kind == Step_kind::work;
                worked = worked || works;
                steps_done += works ? 1.0 : 0.0;
                step.run();
                return recorder.storing.outcome;
            });
    }

    auto run_all() -> std::expected<void, Failure> {
        return repeated([this] { return !steps.empty(); }, [this] { return next(); });
    }

    auto share_done() const -> double {
        const auto left = static_cast<double>(std::ranges::find(steps, Step_kind::end, &Step::kind) - steps.begin());
        return steps.empty() ? 1.0 : (parts_done + steps_done / std::max(steps_done + left, 1.0)) / parts_queued;
    }

    // --- [WINDOWS]

    auto resize(std::uint32_t reduction) -> void {
        const auto fitted = graphics::materials::side_for(stages, budget, reduction);
        std::ranges::for_each(fitted != stages.side ? std::optional{fitted} : std::nullopt, [this](std::uint32_t across) {
            stages.resize(across);
            delivery.forget();
        });
        plan = graphics::materials::plan_memory(stages, budget);
    }

    auto start(const material_window& window, std::vector<std::byte> stated) -> std::expected<void, Failure> {
        const Output output{window};
        const auto source = output.source();
        resize(output.reduction);
        stages.keep(source, output.reduction, budget - plan.peak);
        const auto queued = [&] {
            const auto padded = delivery.padded(output);
            queue(source,
                [=, this](const Window& piece) {
                    stages.keeping = true;
                    delivery.form(padded.formed, source.first, piece, count());
                    stages.keeping = false;
                },
                {Step{.run = [=, this] {
                    delivery.pad(output, padded);
                    stages.finish_keeping();
                    request.clear();
                }}});
            request = std::move(stated);
            return recorder.storing.outcome;
        };
        return stages.side < output.reduction ? failure(Cause::out_of_memory, "one source block exceeds the share of memory this raster may hold")
               : plan.peak > budget           ? failure(Cause::out_of_memory, std::format("the domain needs {:.0f} MB and its share of memory is {:.0f} MB", plan.least / 0x1p20, budget / 0x1p20))
                                              : contain(queued);
    }

    auto forget() -> void {
        steps.clear();
        request.clear();
        surveys.forget();
        stages.forget();
        seams.found = false;
        delivery.forget();
        recorder.storing.outcome = {};
    }

    auto scheduled(std::invocable auto work) -> std::expected<void, Failure> {
        const auto& library = *stages.program->library;
        Schedule schedule{*library.machine, library.queue, pace, stages.program->backing};
        recorder.send = [&](const Pass& pass) { return schedule.run(pass); };
        return schedule.finish(std::move(work)).transform_error([&](Failure cause) {
            forget();
            return cause;
        });
    }

    auto begin(const material_window& window) -> std::expected<void, Failure>;

    auto write(const material_window& window) -> std::expected<void, Failure> {
        return begin(window).and_then([&] { return scheduled([&] { return run_all(); }); });
    }

    // --- [EDITING]

    auto edit(std::shared_ptr<const Program> stated) -> std::expected<void, Failure> {
        const auto same = [](const Node& held, const Node& wanted) static {
            return held.stage == wanted.stage && held.record == wanted.record && held.before == wanted.before && held.second == wanted.second
                   && std::ranges::equal(std::as_bytes(std::span{held.varying}), std::as_bytes(std::span{wanted.varying}));
        };
        const auto prior = stages.program;
        const auto& earlier = prior->surfaces;
        const auto& later = stated->surfaces;
        const auto equal = static_cast<std::size_t>(std::ranges::mismatch(earlier.nodes, later.nodes, same).in1 - earlier.nodes.begin());
        const auto unchanged = earlier.formed == later.formed ? equal : std::min({equal, earlier.formed, later.formed});
        auto measured = std::exchange(surveys.held, {});
        steps.clear();
        request.clear();
        surveys.forming.clear();
        stages.open(std::move(stated));
        surveys.plan(*stages.program);
        surveys.inherit(std::move(measured), unchanged);
        surveys.measured = false;
        stages.keep_before(unchanged);
        seams.forget();
        resize(1U);
        return recorder.storing.outcome;
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALIDATION]

auto window_of(const material_bake& bake) -> material_window {
    return {.planes = bake.planes, .plane_count = bake.plane_count, .rows = bake.rows, .row_mask = bake.row_mask, .first = bake.first, .reduction = bake.reduction};
}

auto validate_domain(const material_program& stated, const material_domain& domain, const material_environment& environment, float footprint) -> std::expected<void, Failure> {
    const auto& program = *stated.state;
    const auto& library = *program.library;
    const auto& [given, passes] = environment;
    const auto* const outline = passes.outline;
    const auto mesh = borrowed(given.mesh);
    const auto samples = Environment{environment}.samples();
    const std::array surfaces{borrowed(domain.positions)};
    const std::array labels{borrowed(domain.charts), borrowed(given.regions)};
    const auto absent = [](const auto& images) static { return std::ranges::all_of(images, [](id<MTLTexture> _Nullable image) static { return image == nil; }); };
    const auto readable = [&](const auto& images, MTLDataType kind) {
        return std::ranges::all_of(images,
            [&](id<MTLTexture> _Nullable image) { return image == nil || (image.width == domain.width && image.height == domain.height && library.accepts(image, MTLTextureUsageShaderRead, kind)); });
    };
    const auto& origin = domain.placement.origin;
    const auto& turn = domain.placement.turn;
    const std::array coordinates{origin.x, origin.y, origin.z, turn.x, turn.y, turn.z, turn.w, domain.overlap, domain.feather, passes.finest};
    const bool sampled = footprint > 0.0F;
    const auto search = passes.exposure != nullptr ? *passes.exposure : Relief_sky_view{};
    const bool relief = passes.exposure != nullptr || passes.finest > 0.0F || passes.weathering != nullptr || passes.wash != nullptr || passes.outline != nullptr || passes.grouping != nullptr
                        || std::ranges::contains(program.surfaces.nodes, weathering_stage, &Node::stage) || given.normals != nullptr
                        || (!sampled && !program.fields(material_field_kind_cavity, material_field_kind_curvature).empty());
    const auto most = library.longest_side();
    const bool pictured = relief || !absent(samples) || !absent(surfaces) || !absent(labels);
    return graphics::scheduling::valid(
        {{.holds = library.state_size > 0U && (library.share_size > 0U || std::ranges::all_of(program.surfaces.nodes, [](const Node& node) static { return node.varying.empty(); })),
             .reason = "the shader libraries lack the buffer layout of a required bake kernel"},
            {.holds = domain.width > 0U && domain.height > 0U && std::max(domain.width, domain.height) <= (pictured ? most : std::uint32_t{1U << std::numeric_limits<float>::digits}),
                .reason = "the domain is empty or longer than this device can address"},
            {.holds = std::isfinite(domain.placement.texel) && (domain.placement.texel > 0.0F || (domain.positions != nullptr && !relief && domain.placement.texel >= 0.0F)),
                .reason = "the domain states no finite meters per texel"},
            {.holds = std::ranges::all_of(coordinates, [](float value) static { return std::isfinite(value); }) && domain.overlap >= 0.0F && domain.feather >= 0.0F && passes.finest >= 0.0F,
                .reason = "the placement and relief scales must be finite, with nonnegative distances"},
            {.holds =
                    !(domain.overlap > 0.0F) || domain.positions != nullptr
                    || ((domain.across != metal_wrap_mode_code_periodic || domain.width >= Seams::least_side) && (domain.down != metal_wrap_mode_code_periodic || domain.height >= Seams::least_side)),
                .reason = "a tile closed by a cut needs 10 texels or more along each side that repeats"},
            {.holds = domain.across <= metal_wrap_mode_code_mirror && domain.down <= metal_wrap_mode_code_mirror, .reason = "the domain uses an unknown wrapping mode"},
            {.holds = search.slices <= relief_slices && search.steps <= relief_steps && search.steps != 1U, .reason = "sky exposure takes up to 64 slices and 2 to 256 steps, 0 for the usual count"},
            {.holds = passes.weathering == nullptr || passes.weathering->steps <= std::max(domain.width, domain.height), .reason = "water travels at most the longer side of the domain"},
            {.holds = domain.padding <= 32767U, .reason = "padding reaches at most 32,767 texels"},
            {.holds = outline == nullptr || (outline->mask != nullptr && outline->channel < sizeof(simd_float4) / sizeof(float)), .reason = "an outline needs a mask and one of its four channels"},
            {.holds = outline == nullptr || std::max(domain.width, domain.height) <= (domain.across == metal_wrap_mode_code_periodic || domain.down == metal_wrap_mode_code_periodic ? 16384U : 32767U),
                .reason = "a drawn outline takes 16,384 texels a side where it repeats and 32,767 elsewhere"},
            {.holds = (passes.wash == nullptr || library.lanes(passes.wash->property) > passes.wash->lane)
                      && (passes.grouping == nullptr || library.lanes(passes.grouping->property) > passes.grouping->lane),
                .reason = "wash and grouping read a lane their property does not have"},
            {.holds =
                    readable(samples, MTLDataTypeFloat) && readable(surfaces, MTLDataTypeFloat) && readable(labels, MTLDataTypeUInt) && (mesh == nil || mesh.pixelFormat == MTLPixelFormatRGBA32Float),
                .reason = "the input maps must be readable on this device at the domain size, with unsigned chart and region labels and RGBA32Float mesh surroundings"}});
}

auto validate_window(const material_raster& raster, const material_window& window) -> std::expected<void, Failure> {
    const auto& program = *raster.stages.program;
    const auto& library = *program.library;
    const auto& domain = raster.domain.bounds;
    const auto planes = viewed(window.planes, window.plane_count);
    const Output output{window};
    const auto target = output.size();
    const auto reduction = output.reduction;
    const bool inside = window.first.x < domain.width && window.first.y < domain.height && std::max(1UZ, target.width) <= (domain.width - window.first.x) / reduction
                        && std::max(1UZ, target.height) <= (domain.height - window.first.y) / reduction;
    std::vector<id<MTLTexture> _Nullable> outputs{output.rows};
    outputs.append_range(planes | std::views::transform(&material_plane::texture) | std::views::transform(borrowed));
    const auto writable = [&](const material_plane& plane) {
        const auto texture = borrowed(plane.texture);
        return texture.width == target.width && texture.height == target.height && library.accepts(texture, MTLTextureUsageShaderWrite, pixel_type(texture.pixelFormat)) && std::isfinite(plane.least)
               && std::isfinite(plane.most);
    };
    return graphics::scheduling::valid(
        {{.holds = inside && (output.rows != nil || !planes.empty()), .reason = "the output window and its source blocks must fit inside the domain"},
            {.holds = planes.size() == window.plane_count && std::ranges::all_of(planes, [&](const material_plane& plane) { return library.lanes(plane.property) > 0U; }),
                .reason = "a plane or its property is missing"},
            {.holds = std::ranges::all_of(planes, writable), .reason = "every plane needs a writable texture on this device at the common output size and a finite range"},
            {.holds = library.rows(output.rows, window.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(outputs, raster.supplied, program.images), .reason = "the bake destinations overlap one another or a material input"}});
}

}

// --- [BAKING]

auto material_raster::begin(const material_window& window) -> std::expected<void, Failure> {
    auto stated = request_of(window);
    return stated == request && !steps.empty() ? std::expected<void, Failure>{} : validate_window(*this, window).and_then([&] { return start(window, std::move(stated)); });
}

auto graphics::materials::baked(const material_program& program, const material_bake& bake, float footprint) -> std::expected<void, Failure> {
    return validate_domain(program, bake.domain, bake.environment, footprint).and_then([&] {
        material_raster raster{program.state, bake.domain, bake.environment, 1.0F, bake.pace, footprint};
        return raster.write(window_of(bake));
    });
}

auto graphics::materials::encoded(const material_program& program, const material_bake& bake, id<MTLCommandBuffer> commands) -> std::expected<void, Failure> {
    const auto& library = *program.state->library;
    auto& pipelines = library.machine->pipelines();
    std::vector<Pass> passes{};
    const auto gathered = [&] {
        material_raster raster{program.state, bake.domain, bake.environment, 1.0F, bake.pace};
        raster.recorder.send = [&](const Pass& pass) -> std::expected<void, Failure> {
            passes.push_back(pass);
            return {};
        };
        return raster.begin(window_of(bake)).and_then([&] { return raster.run_all(); });
    };
    const auto dispatch = [&](id<MTLComputeCommandEncoder> encoder) {
        const id backing = program.state->backing;
        NSMutableSet<id<MTLAllocation>>* const retained = commands.retainedReferences ? nil : [NSMutableSet new];
        const auto consumers = filled(backing != nil || retained != nil ? commands : nil);
        std::ranges::for_each(consumers, [&](id<MTLCommandBuffer> consumer) {
            [consumer addCompletedHandler:^(id<MTLCommandBuffer>) {
                static_cast<void>(retained);
                static_cast<void>(backing);
            }];
        });
        return graphics::scheduling::encoded(pipelines, passes, encoder, retained);
    };
    const auto sent = [&] -> std::expected<void, Failure> {
        const auto taken = graphics::scheduling::load(pipelines, passes, bake.pace);
        return std::isinf(taken) ? failure(Cause::invalid, "no bake has timed every pass of this material yet")
               : taken > 1.0     ? failure(Cause::invalid, std::format("the requested bake needs {:.2f} times the time budget of one command", taken))
                                 : graphics::scheduling::with_encoder([commands computeCommandEncoder], "the command buffer opened no encoder", dispatch);
    };
    return commands.device != library.device()                ? failure(Cause::invalid, "the command buffer and program use different devices")
           : commands.status > MTLCommandBufferStatusEnqueued ? failure(Cause::invalid, "the bake requires a command buffer still open for encoding")
                                                              : validate_domain(program, bake.domain, bake.environment, 0.0F).and_then(gathered).and_then(sent);
}

auto graphics::materials::rasterized(const material_program& program, const material_domain& domain, scheduling_pace pace, std::uint64_t wanted) -> std::expected<Baked_maps, Failure> {
    const auto device = program.state->library->device();
    const auto array = [&](std::uint64_t mask) {
        return graphics::scheduling::Shape{.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(domain.width, domain.height, 1U), .slices = static_cast<std::size_t>(std::popcount(mask))};
    };
    const auto surveyed = [&](id<MTLBuffer> found) -> std::expected<Baked_maps, Failure> {
        material_raster raster{program.state, domain, {}, 0.5F, pace};
        const Window all = raster.domain.all();
        const auto count = raster.count();
        const auto every = static_cast<double>(std::popcount(wanted)) * sizeof(simd_float4) * all.texels();
        const bool once = 2.0 * every + raster.plan.peak <= static_cast<double>(graphics::materials::available(device));
        const id<MTLTexture> formed = once && wanted != 0U ? raster.recorder.storing.image(array(wanted)) : nil;
        const auto written = [&](const Tile& tile, id<MTLBuffer> state, id<MTLTexture> into, std::uint64_t mask) {
            raster.delivery.write_rows(tile, state, {.texture = into, .mask = mask, .whole = true}, tile.first);
        };
        const auto compared = [&](const Window& part) {
            std::ranges::for_each(tiles_in(part, raster.domain.extent, raster.stages.side), [&](const Tile& tile) {
                auto settings = raster.domain.region(tile, raster.stages.side);
                settings.rows = wanted;
                const id<MTLBuffer> state = raster.seams.form(tile, count);
                raster.recorder.enqueue(Recorder::pass({.name = "material_rows_compared"}, tile, {}, {{0U, found}, {3U, state}}, settings));
                std::ranges::for_each(filled(formed), [&](id<MTLTexture> into) { written(tile, state, into, wanted); });
            });
        };
        const auto kept = [&] -> std::expected<Baked_maps, Failure> {
            const auto& survey = *static_cast<const material_survey*>(found.contents);
            const auto rows = std::uint64_t{survey.varying[1]} << 32U | survey.varying[0];
            const auto texel = domain.placement.texel;
            const packed_float2 extent{texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)};
            const auto described = [&](id<MTLTexture> _Nullable image) {
                return Baked_maps{.maps = {.uniform_texel = survey.texel, .rows = (__bridge void*)image, .row_mask = rows, .extent = extent}, .rows = image};
            };
            const auto packed = [&](id<MTLTexture> image) {
                Schedule schedule{*program.state->library->machine, program.state->library->queue, pace, program.state->backing};
                auto varying = std::views::indices(std::uint32_t{material_texel_rows}) | std::views::filter([=](std::uint32_t row) { return (rows >> row & 1U) != 0U; });
                return schedule.finish([&] {
                    return each(varying, [&](std::uint32_t row) {
                        const auto from = material_row_slice(wanted, row);
                        const auto into = material_row_slice(rows, row);
                        const auto copy = [=](id<MTL4ComputeCommandEncoder> encoder) {
                            [encoder copyFromTexture:formed sourceSlice:from sourceLevel:0U toTexture:image destinationSlice:into destinationLevel:0U sliceCount:1U levelCount:1U];
                        };
                        return schedule.run(
                            Command{.touched = {{.resource = formed}, {.resource = image, .written = true}}, .encode = copy, .bytes = domain.width * std::size_t{domain.height} * sizeof(simd_float4)});
                    });
                });
            };
            const auto formed_again = [&](id<MTLTexture> image) {
                raster.queue(all, [&](const Window& part) {
                    std::ranges::for_each(tiles_in(part, raster.domain.extent, raster.stages.side), [&](const Tile& tile) { written(tile, raster.seams.form(tile, count), image, rows); });
                });
                return raster.scheduled([&] { return raster.run_all(); });
            };
            return rows == 0U                        ? std::expected<Baked_maps, Failure>{described(nil)}
                   : rows == wanted && formed != nil ? std::expected<Baked_maps, Failure>{described(formed)}
                                                     : graphics::scheduling::texture(device, array(rows)).and_then([&](id<MTLTexture> image) {
                                                           return (formed != nil ? packed(image) : formed_again(image)).transform([&] { return described(image); });
                                                       });
        };
        raster.queue(all, compared);
        return raster.scheduled([&] { return raster.run_all(); }).and_then(kept);
    };
    return validate_domain(program, domain, {}, 0.0F).and_then([&] { return graphics::scheduling::buffer(device, bytes(material_survey{})); }).and_then(surveyed);
}
