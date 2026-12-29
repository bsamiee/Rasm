#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <array>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "domain.hxx"
#include "evaluations.hxx"
#include "formings.hxx"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/weathering/exposure.h"
#include "steps.hxx"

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

struct Measured_place {
    std::size_t survey;
    std::size_t entry;

    auto operator==(const Measured_place&) const -> bool = default;
};

struct Relief_field {
    bool shelters{};
    float radius{};
    bool pieces MEANING("Holds means over the pieces of its surface in place of a number for each texel"){};
    std::optional<Measured_place> relief MEANING("Where the numbers of those means lie, nowhere for a property the host finished"){};
    id<MTLTexture> _Nullable map{};

    auto answers(const Relief_field& other) const -> bool { return shelters == other.shelters && std::is_eq(radius <=> other.radius) && pieces == other.pieces && relief == other.relief; }
};

struct Field_reading {
    std::uint32_t field;
    std::optional<Measured_place> relief{};
    std::optional<Measured_place> pieces{};

    auto surveys() const -> std::vector<std::size_t> { return std::array{relief, pieces} | std::views::join | std::views::transform(&Measured_place::survey) | std::ranges::to<std::vector>(); }
};

enum class Formed_map : std::uint8_t { relief, matter, bed, grains, falls, stance, sources, taken, divided, pieces };

struct Formed_plane {
    MTLPixelFormat format{};
    std::vector<material_lane> lanes;
    id<MTLTexture> _Nullable texture{};
};

struct Relief_forming {
    id<MTLTexture> _Nullable heights{};
    std::map<Formed_map, Formed_plane> planes{};

    auto texture(Formed_map map) const -> id<MTLTexture> _Nullable {
        const auto found = planes.find(map);
        return found != planes.end() ? found->second.texture : nil;
    }
};

// --- [REQUESTS]

struct Relief_requests {
    imaging_relief_sky_view search{};
    bool opens{};
    std::optional<imaging_relief_erosion> weathering{};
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
    Surveys(Recorder& into, const Domain& over, const Environment& around)
        : recorder{into}, domain{over}, environment{around} {}

    Surveys(const Surveys&) = delete;

    Recorder& recorder;
    const Domain& domain;
    const Environment& environment;
    Wanted_measures wanted{};
    float span{};
    bool exposed{};
    std::vector<Relief_survey> held{};
    std::vector<Stage_surveys> sites{};
    std::vector<std::vector<Field_reading>> readings{};
    std::map<std::size_t, Relief_forming> forming{};
    const Surveys* _Nullable storms{};
    std::vector<std::vector<std::size_t>> nodes{};

    auto plan(const Program& program, const Evaluations& evaluations, std::span<const Forming_plan> formings) -> void;

    auto ask(Wanted_measures more) {
        const Wanted_measures joined{.sky = wanted.sky || more.sky, .shape = wanted.shape || more.shape};
        const bool changed = std::exchange(wanted, joined) != joined;
        return held | std::views::filter([changed](const Relief_survey& survey) { return changed && survey.external; });
    }

    auto forget() -> void;

    auto whole(const Relief_survey& survey) const -> bool { return survey.entire || requests_of(survey).whole(); }

    MEANING("Whether anything is asked of it that its surface has to be formed for") auto forms(const Relief_survey& survey) const -> bool;

    auto finest() const -> float;

    auto pitch() const -> float;

    auto window_over(const Relief_survey& survey, const Window& need) const -> Window;

    auto covers(const Relief_survey& survey, const Window& need) const -> bool;

    MEANING("Surface a survey is taken of, or the last one") auto surface_of(std::optional<std::size_t> survey) const -> std::size_t {
        return at(survey).transform(&Relief_survey::source).value_or(nodes.size() - 1U);
    }

    MEANING("Surveys read by a window of the last surface, or by another survey, each with the texels it has to answer for. One of the whole domain is made ahead of every window, so what lies under "
            "it is needed no more") auto
    needs_of(const Window& window, std::optional<std::size_t> reader = std::nullopt) const -> std::map<std::size_t, Window>;

    auto bytes_over(const Relief_survey& survey, const Window& over) const -> Held_bytes;

    auto begin(std::size_t index, const Window& over) -> void;

    auto finish(std::size_t index, const Window& over, const Window& need) -> void;

    auto at(std::optional<std::size_t> index) const -> std::optional<const Relief_survey&> {
        return index.transform([this](std::size_t place) -> const Relief_survey& { return held[place]; });
    }

    auto behind(std::size_t evaluation) const -> std::optional<const Relief_survey&>;

    auto maps_of(std::size_t evaluation) const -> std::map<std::uint32_t, Field_maps>;

    auto requests_of(const Relief_survey& survey) const -> Relief_requests;

    auto search_of(imaging_relief_sky_view stated) const -> imaging_relief_sky_view;

    auto search_of(const Relief_requests& requests, const Relief_field& field) const -> imaging_relief_sky_view;

    auto crosses(const Relief_survey& survey) const -> bool {
        const auto requests = requests_of(survey);
        return requests.whole() || requests.wash;
    }

    auto measured_before(std::size_t surface) const -> bool {
        const auto measures = [surface, this](std::size_t index) { return sites[index + 1U].input || !sites[index + 1U].fields.empty() || (index + 1U < surface && sites[index + 1U].output); };
        return (surface > 0U && sites[0].output) || std::ranges::any_of(nodes[surface], measures);
    }

private:
    struct Support;

    auto map_at(std::optional<Measured_place> place) const -> id<MTLTexture> _Nullable;

    auto support_of(const Relief_survey& survey) const -> Support;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto convexity_radii(const Program& program) -> std::vector<float>;

}

#pragma clang assume_nonnull end
