#include "unit_lists.hpp"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTypes.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "following.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "layouts/unit_list.h"
#include "layouts/unit_tally.hpp"
#include "library.hpp"

using data::outcomes::each;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::scheduling::viewed;

#pragma clang assume_nonnull begin

namespace graphics::materials {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Bound_layout {
    std::reference_wrapper<const Library> library;
    std::string kernels;
    Range record;
    std::vector<id<MTLAllocation>> pictures;
    material_unit_site site;

    auto pass(std::string_view kernel, MTLSize grid) const -> Pass {
        return {
            .kernel = {.name = kernels + std::string{kernel}},
            .grid = grid,
            .arguments = {{.slot = 0U, .value = record}, {.slot = 1U, .value = bytes(site)}},
            .reached = pictures,
        };
    }

    auto run(std::span<const Pass> passes) const -> std::expected<void, Failure> {
        return library.get().queue->submit([&](Schedule& schedule) { return schedule.run(passes); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Item>
auto read(id<MTLBuffer> buffer, std::size_t count) -> std::span<const Item> {
    return viewed(static_cast<const Item*>(buffer.contents), count);
}

auto bound_layout(const Library& library, const Layout_record& layout, material_unit_site site) -> std::expected<Bound_layout, Failure> {
    return with_made_lists(*layout.stage, layout.made, {}).and_then([&](const Record_bytes& record) {
        return uploaded(library.device(), record).transform([&](id<MTLBuffer> held) {
            const auto textures = layout.made.pictures | std::views::transform([&](const Picture_slot& slot) { return borrowed(got<field_picture_slot>(layout.made.at(slot.at)).texture); });
            const auto present = textures | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; });
            return Bound_layout{
                .library = library,
                .kernels = layout.kernels,
                .record = {.buffer = held, .offset = record.laid_at(layout.at)},
                .pictures = present | std::ranges::to<std::vector<id<MTLAllocation>>>(),
                .site = site,
            };
        });
    });
}

auto measured(const Bound_layout& layout) -> std::expected<material_unit_measure, Failure> {
    return scheduling::buffer(layout.library.get().device(), sizeof(material_unit_measure), MTLResourceStorageModeShared).and_then([&](id<MTLBuffer> found) {
        auto pass = layout.pass("_measured", MTLSizeMake(1U, 1U, 1U));
        pass.arguments.push_back({.slot = 2U, .value = Range{.buffer = found}});
        pass.written = {found};
        return layout.run(std::span{&pass, 1UZ}).transform([&] { return read<material_unit_measure>(found, 1U).front(); });
    });
}

auto found_within(const Bound_layout& layout, std::span<const Unit_search> searches, material_unit_totals room) -> std::expected<std::expected<Set_units, material_unit_totals>, Failure> {
    scheduling::Storing storing{.device = layout.library.get().device()};
    const auto totals = storing.copy(std::array{material_unit_totals{}});
    const auto units = storing.room<material_set_unit>(room.units, MTLResourceStorageModeShared);
    const auto corners = storing.room<material_set_corner>(room.corners, MTLResourceStorageModeShared);
    const auto searched = [&](const Unit_search& search) {
        auto pass = layout.pass("_listed", MTLSizeMake(search.columns, search.rows, 1U));
        auto window = search.window;
        window.unit_capacity = room.units;
        window.corner_capacity = room.corners;
        pass.arguments.append_range(std::array<scheduling::Argument, 4U>{
            {{.slot = 2U, .value = bytes(window)}, {.slot = 3U, .value = Range{.buffer = totals}}, {.slot = 4U, .value = Range{.buffer = units}}, {.slot = 5U, .value = Range{.buffer = corners}}}
        });
        pass.written = {totals, units, corners};
        return pass;
    };
    const auto passes = searches | std::views::filter([](const Unit_search& search) static { return search.columns > 0U && search.rows > 0U; }) | std::views::transform(searched);
    return storing.outcome.and_then([&] { return layout.run(passes | std::ranges::to<std::vector>()); }).transform([&] -> std::expected<Set_units, material_unit_totals> {
        const auto found = read<material_unit_totals>(totals, 1U).front();
        return found.units <= room.units && found.corners <= room.corners
                   ? std::expected<Set_units, material_unit_totals>{arranged(read<material_set_unit>(units, found.units), read<material_set_corner>(corners, found.corners))}
                   : std::unexpected{found};
    });
}

auto set_out(const Library& library, const Layout_record& record, const material_unit_request& request, std::uint32_t object) -> std::expected<Set_units, Failure> {
    return bound_layout(library, record, {.object = object, .stretch = request.stretch, .tile = request.tile}).and_then([&](const Bound_layout& layout) {
        return measured(layout).and_then([&](const material_unit_measure& measure) {
            const auto regions = faces(record, request, measure);
            return searches(regions, measure, request.state).and_then([&](const std::vector<Unit_search>& stated) {
                return found_within(layout, stated, expected_units(stated))
                    .and_then([&](std::expected<Set_units, material_unit_totals> found) -> std::expected<Set_units, Failure> {
                        const auto again = [&](material_unit_totals needed) {
                            return found_within(layout, stated, needed).and_then([](std::expected<Set_units, material_unit_totals> whole) static -> std::expected<Set_units, Failure> {
                                return whole ? std::expected<Set_units, Failure>{*std::move(whole)} : failure(Cause::diverged, "a layout listed more units than it had counted a moment before");
                            });
                        };
                        return found ? std::expected<Set_units, Failure>{*std::move(found)} : again(found.error());
                    })
                    .transform([&](const Set_units& found) {
                        auto cut = cut_out(record, found, regions, measure);
                        cut.repeat = measure.repeat;
                        return cut;
                    });
            });
        });
    });
}

auto prepared(const material_design& design, std::optional<const material_instance&> instance, const material_unit_request& request)
    -> std::expected<std::pair<std::reference_wrapper<const Library>, Layout_record>, Failure> {
    const auto* const library = static_cast<const Library*>(design.host.get());
    const auto given = instance ? viewed(instance->given, instance->given_count) : std::span<const material_node>{};
    const auto published = [&](std::string_view kernel) { return library->queue->library(std::string{kernel}) != nil; };
    return library == nullptr                             ? failure(Cause::unsupported, "the library was opened without a device")
           : request.state != material_unit_state_set_out ? failure(Cause::unsupported, "units are listed as set out. Their fired shape is the stage's own and is not listed yet")
                                                          : layout_record(design, given, instance ? instance->object : 0U, request.node, published).transform([&](Layout_record record) {
                                                                return std::pair{std::cref(*library), std::move(record)};
                                                            });
}

}
}

// --- [INTERFACE]

auto material_design_units_read(const material_design* design,
    const material_instance* _Nullable instance,
    const material_unit_request* request,
    material_unit_list* list,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return graphics::materials::answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto stated = data::outcomes::borrowed(instance);
        return graphics::materials::prepared(*design, stated, *request).and_then([&](const auto& held) {
            const auto& [library, record] = held;
            return graphics::materials::set_out(library, record, *request, stated ? stated->object : 0U).transform([&](const graphics::materials::Set_units& found) {
                graphics::materials::write(record, found, graphics::materials::counted(found.units, found.corners, request->saw), *list);
            });
        });
    }));
}

auto material_design_starts_read(const material_design* design,
    const material_instance* _Nullable instance,
    const material_unit_request* request,
    material_unit_start* _Nullable starts,
    size_t capacity,
    size_t* count,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return graphics::materials::answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        constexpr std::array landings{material_landing_ends, material_landing_joint, material_landing_middle};
        const auto stated = data::outcomes::borrowed(instance);
        const auto measured = [&](const auto& held) {
            const auto& [library, record] = held;
            return data::outcomes::traverse(std::views::cartesian_product(landings, landings), [&](const auto& landing) {
                const auto [up, along] = landing;
                return graphics::materials::set_out(library, graphics::materials::landed(record, along, up), *request, stated ? stated->object : 0U)
                    .transform([&](const graphics::materials::Set_units& found) {
                        return graphics::materials::start_of(found, graphics::materials::counted(found.units, found.corners, request->saw), along, up);
                    });
            });
        };
        const auto walled = [&](const auto& held) {
            return !held.second.objects.empty() ? measured(held) : failure(Cause::invalid, "a layout starts somewhere only on a wall, and the instance gives none");
        };
        const auto give = [&](const std::vector<material_unit_start>& found) {
            std::ranges::copy(found | std::views::take(starts != nullptr ? capacity : 0UZ), viewed(starts, capacity).begin());
            *count = found.size();
        };
        return graphics::materials::prepared(*design, stated, *request).and_then(walled).transform(give);
    }));
}

#pragma clang assume_nonnull end
