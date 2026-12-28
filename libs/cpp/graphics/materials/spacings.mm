#include "spacings.hpp"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTypes.h>

#include <cstddef>
#include <expected>
#include <mutex>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "library.hpp"
#include "lists.hpp"

using data::outcomes::each;
using graphics::scheduling::contain;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;

#pragma clang assume_nonnull begin

namespace graphics::materials {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Variant_buffers {
    std::vector<Pass> passes{};
    id<MTLBuffer> steps{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto prepared(const Library& library, const Node& node, const Pattern_record& record) -> std::expected<Variant_buffers, Failure> {
    constexpr auto row = material_stated_steps_limit * sizeof(Pattern_steps);
    const auto& definition = *library.catalog->record(node.stage);
    const auto steps = scheduling::buffer(library.device(), record.variants() * row, MTLResourceStorageModeShared);
    return steps.and_then([&](id<MTLBuffer> found) {
        Variant_buffers made{.steps = found};
        const auto varied = [&](std::size_t variant) -> std::expected<void, Failure> {
            const auto bytes = record.written(node.made, variant);
            return blocks_of(definition, bytes, node.place).and_then([&](const Record_blocks& blocks) {
                return linked(library.device(), bytes, blocks).transform([&](id<MTLBuffer> held) {
                    made.passes.push_back({
                        .kernel = {.name = record.kernel},
                        .grid = MTLSizeMake(1U, 1U, 1U),
                        .arguments = {{.slot = 0U, .value = Range{.buffer = held, .offset = blocks.place(record.at)}}, {.slot = 1U, .value = Range{.buffer = found, .offset = variant * row}}},
                        .written = {found},
                    });
                });
            });
        };
        return each(std::views::indices(record.variants()), varied).transform([&] { return std::move(made); });
    });
}

auto measured(const Program& program) -> std::expected<Spacing_rows, Failure> {
    const auto& library = *program.library;
    auto& pipelines = library.machine->pipelines();
    auto records = pattern_records(program.surfaces, *library.catalog, [&](std::string_view kernel) { return pipelines.library(std::string{kernel}) != nil; });
    std::vector<Variant_buffers> variants{};
    const auto prepare = [&](const Pattern_record& record) {
        return prepared(library, program.surfaces.nodes[record.node], record).transform([&](Variant_buffers made) { variants.push_back(std::move(made)); });
    };
    const auto run = [&] {
        Schedule schedule{*library.machine, library.queue};
        return schedule.finish([&] { return each(variants, [&](const Variant_buffers& made) { return schedule.run(std::span{made.passes}); }); });
    };
    const auto read = [&] {
        const auto steps = variants | std::views::transform([](const Variant_buffers& made) static {
            return scheduling::viewed(static_cast<const Pattern_steps*>(made.steps.contents), made.passes.size() * material_stated_steps_limit);
        }) | std::ranges::to<std::vector>();
        return spacing_rows(std::move(records), steps);
    };
    return each(records, prepare).and_then([&] { return variants.empty() ? std::expected<void, Failure>{} : run(); }).transform(read);
}

}
}

// --- [INTERFACE]

auto material_program_spacings_read(material_program* program, const material_spacing* _Nullable* _Nonnull spacings, size_t* count, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return graphics::materials::answered(data::outcomes::borrowed(error), contain([&]() -> std::expected<void, Failure> {
        auto& kept = program->state->spacings;
        const std::scoped_lock held{kept.guard};
        const auto keep = [&] { return graphics::materials::measured(*program->state).transform([&](graphics::materials::Spacing_rows rows) { kept.rows.emplace(std::move(rows)); }); };
        return (kept.rows ? std::expected<void, Failure>{} : keep()).transform([&] {
            *spacings = kept.rows->rows.data();
            *count = kept.rows->rows.size();
        });
    }));
}

#pragma clang assume_nonnull end
