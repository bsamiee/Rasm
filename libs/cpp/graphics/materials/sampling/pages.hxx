#pragma once

// IWYU pragma: begin_exports
#include <compare>
#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <vector>

#include "data/outcomes/lookup.hxx"
#include "graphics/materials/bake.h"
#include "graphics/materials/baking/steps.hxx"
#include "graphics/materials/baking/surveys.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.hxx"

#include "pages.h"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Page {
    std::uint32_t object{};
    std::uint32_t level{};
    std::uint32_t x{};
    std::uint32_t y{};

    auto operator<=>(const Page&) const = default;
};

struct Page_levels {
    static constexpr auto usual_bias = 0.5F;

    explicit Page_levels(const material_domain& domain);

    material_pages table{};

    auto at(std::uint32_t level) const [[clang::lifetimebound]] -> const material_level& { return std::span{table.level}[level]; }

    auto closes() const -> bool;

    auto page_of(std::uint32_t key) const -> Page;

    auto closing(const Page& page) const -> std::uint32_t;

    auto needed(std::span<const Page> seen, std::uint32_t bias) const -> std::set<Page>;
};

struct Page_map {
    MTLPixelFormat format{};
    std::string kernel{};
    std::vector<std::byte> settings{};
    double weight{1.0};
    id<MTLTexture> _Nullable texture{};
    std::vector<bool> done{};

    auto answers(const Page_map& other) const -> bool { return kernel == other.kernel && settings == other.settings; }
};

struct Survey_pages {
    std::vector<Page_map> maps{};
    std::size_t sky{};
    std::vector<std::size_t> fields{};
};

struct Page_slot {
    std::optional<Page> held{};
    std::uint64_t used MEANING("Call that last read it"){};
};

struct Relief_pages {
    Relief_pages(Recorder& into [[clang::lifetimebound]], const material_domain& domain)
        : recorder{into}, levels{domain} {}

    Relief_pages(const Relief_pages&) = delete;

    Recorder& recorder;
    Page_levels levels;
    std::vector<Survey_pages> surveys{};
    std::vector<Page_slot> slots{};
    std::map<Page, std::uint32_t> places MEANING("Slot of each page a slot holds"){};
    std::set<Page> needed MEANING("Pages the points of this call read, and all that measure them"){};
    id<MTLBuffer> listed{};
    id<MTLBuffer> numbers{};

    auto maps(this auto& self) { return self.surveys | std::views::transform(&Survey_pages::maps) | std::views::join; }

    auto count() const -> std::size_t { return slots.size(); }

    auto slot_of(const Page& page) const -> std::uint32_t { return data::outcomes::find(places, page).value_or(0U); }

    auto slot_bytes() const -> std::size_t;

    auto plan(const Surveys& measured, std::span<const std::optional<std::size_t>> same = {}) -> void;

    auto reserve(std::size_t count) -> void;

    auto choose(std::span<const Page> seen, std::span<const std::uint32_t> objects, std::uint64_t turn) -> void;

    auto arguments(float bias) const -> std::vector<scheduling::Argument>;

    auto unprepared(const Page_map& map) const -> std::vector<Page>;

    auto records(std::span<const Page> pages, const std::map<std::uint32_t, std::uint32_t>& positions) const -> id<MTLBuffer>;

    auto measure(std::size_t survey, std::size_t map, id<MTLBuffer> records, std::size_t pages) const -> void;

    auto mark(Page_map& map, std::span<const Page> pages) const -> void;

    MEANING("Has the pages of one object prepared anew") auto drop(std::uint32_t object) -> void;

    auto forget() -> void;

private:
    auto allocate() -> void;
    auto list(std::span<const std::uint32_t> objects) -> void;
};

}

#pragma clang assume_nonnull end
