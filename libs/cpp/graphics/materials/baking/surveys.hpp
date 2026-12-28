#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "domain.hpp"
#include "evaluations.hpp"
#include "formings.hpp"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/weathering/exposure.h"
#include "steps.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MAPS]

struct Exposure_maps {
    id<MTLTexture> _Nullable sky;
    id<MTLTexture> _Nullable ground;
    id<MTLTexture> _Nullable runoff;
    id<MTLTexture> _Nullable regions;
    id<MTLTexture> _Nullable heights;
    id<MTLTexture> _Nullable washed;
    id<MTLTexture> _Nullable soil;
    id<MTLTexture> _Nullable unworn;
    float finest;
    std::uint32_t lane;
};

struct Relief_field {
    bool shelters{};
    float radius{};
    id<MTLTexture> _Nullable map{};

    auto answers(const Relief_field& other) const -> bool { return shelters == other.shelters && std::is_eq(radius <=> other.radius); }
};

struct Field_reading {
    std::uint32_t field;
    std::size_t survey;
    std::size_t entry;
};

struct Relief_forming {
    id<MTLTexture> _Nullable heights;
    id<MTLTexture> _Nullable relief;
    id<MTLTexture> _Nullable taken;
    id<MTLTexture> _Nullable divided;
    id<MTLTexture> _Nullable matter;
    id<MTLTexture> _Nullable bed;
    id<MTLTexture> _Nullable grains;
    id<MTLTexture> _Nullable falls;
    id<MTLTexture> _Nullable stance;
    id<MTLTexture> _Nullable sources;
};

// --- [REQUESTS]

struct Relief_requests {
    Relief_sky_view search{};
    bool opens{};
    std::optional<Relief_erosion> weathering{};
    std::optional<material_wash> wash{};
    std::optional<material_grouping> grouping{};
    float finest{};

    auto whole() const -> bool { return weathering || grouping; }
};

struct Relief_survey {
    std::size_t source;
    bool external{};
    std::optional<material_weathering> exposure{};
    std::vector<Relief_field> fields{};
    bool entire{};
    std::optional<Exposure_maps> around{};
    std::optional<Window> covered{};
    Window mapped{};

    auto answers(const Relief_survey& other) const -> bool {
        const auto same = [](const auto& held, const auto& wanted) static { return std::ranges::equal(std::as_bytes(std::span{held}), std::as_bytes(std::span{wanted})); };
        return source == other.source && external == other.external && entire == other.entire && exposure.has_value() == other.exposure.has_value()
               && (!exposure || same(std::span{&*exposure, 1UZ}, std::span{&*other.exposure, 1UZ})) && std::ranges::equal(fields, other.fields, &Relief_field::answers);
    }

    auto forget() -> void {
        around.reset();
        covered.reset();
        std::ranges::for_each(fields, [](Relief_field& field) static { field.map = nil; });
    }
};

struct Stage_surveys {
    std::optional<std::size_t> input{};
    std::optional<std::size_t> output{};
    std::vector<std::size_t> fields{};

    auto each() const -> std::vector<std::size_t> { return std::views::concat(std::array{input, output} | std::views::join, fields) | std::ranges::to<std::vector>(); }
};

// --- [SURVEYS]

struct Wanted_measures {
    bool sky{};
    bool shape{};

    auto operator==(const Wanted_measures&) const -> bool = default;
};

struct Surveys {
    Surveys(Recorder& into, const Environment& around)
        : recorder{into}, environment{around} {}

    Surveys(const Surveys&) = delete;

    Recorder& recorder;
    const Environment& environment;
    Wanted_measures wanted{};
    float span{};
    bool exposed{};
    std::vector<Relief_survey> held{};
    std::vector<Stage_surveys> sites{};
    std::vector<std::vector<Field_reading>> readings{};
    std::map<std::size_t, Relief_forming> forming{};
    const Surveys* _Nullable storms{};
    bool measured{};
    std::vector<std::vector<std::size_t>> nodes{};

    auto plan(const Program& program, const Evaluations& evaluations, std::span<const Forming_plan> formings) -> void;

    auto inherit(std::vector<Relief_survey> earlier, std::predicate<const Relief_survey&> auto stays) -> void {
        std::ranges::for_each(held | std::views::filter(stays), [&](Relief_survey& survey) {
            const auto found = std::ranges::find_if(earlier, [&](const Relief_survey& known) { return known.answers(survey); });
            std::ranges::for_each(found != earlier.end() ? std::optional{std::move(*found)} : std::nullopt, [&](Relief_survey& known) { survey = std::move(known); });
        });
    }

    auto ask(Wanted_measures more) -> void;

    auto forget() -> void;

    auto whole(const Relief_survey& survey) const -> bool { return survey.entire || requests_of(survey).whole(); }

    auto finest() const -> float;

    auto pitch() const -> float;

    auto window_over(const Relief_survey& survey, const Window& need) const -> Window;

    auto covers(const Relief_survey& survey, const Window& need) const -> bool;

    auto needs_of(const Window& window, std::size_t count) const -> std::map<std::size_t, Window>;

    auto bytes_over(const Relief_survey& survey, const Window& over) const -> Held_bytes;

    auto begin(std::size_t index, const Window& over) -> void;

    auto planes_of(std::size_t index) const -> std::vector<material_plane>;

    auto finish(std::size_t index, const Window& over, const Window& need) -> void;

    auto release(std::size_t index) -> void { forming.erase(index); }

    auto at(std::optional<std::size_t> index) const -> std::optional<const Relief_survey&> {
        return index.transform([this](std::size_t place) -> const Relief_survey& { return held[place]; });
    }

    auto behind(std::size_t evaluation) const -> std::optional<const Relief_survey&>;

    auto maps_of(std::size_t evaluation) const -> std::map<std::uint32_t, id<MTLTexture>>;

    auto requests_of(const Relief_survey& survey) const -> Relief_requests;

    auto search_of(Relief_sky_view stated) const -> Relief_sky_view;

    auto search_of(const Relief_requests& requests, const Relief_field& field) const -> Relief_sky_view;

    auto crosses(const Relief_survey& survey) const -> bool {
        const auto requests = requests_of(survey);
        return requests.whole() || requests.wash;
    }

    auto measured_before(std::size_t surface) const -> bool {
        const auto measures = [surface, this](std::size_t index) { return sites[index + 1U].input || !sites[index + 1U].fields.empty() || (index + 1U < surface && sites[index + 1U].output); };
        return (surface > 0U && sites[0].output) || std::ranges::any_of(nodes[surface], measures);
    }

private:
    auto measure(imaging_relief asked, const Window& over, const Window& need, id<MTLTexture> levels, imaging_relief_role role) const -> id<MTLTexture>;

    struct Support;

    auto support_of(const Relief_survey& survey) const -> Support;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto search_weight(const Relief_sky_view& search, float texel) -> double;

auto convexity_radii(const Program& program) -> std::vector<float>;

}

#pragma clang assume_nonnull end
