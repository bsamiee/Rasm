#pragma once

#include <compare>
#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <span>
#include <vector>

#include "graphics/materials/bake.h"
#include "pages.h"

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

    Material_pages table{};

    auto closes() const -> bool;

    auto page_of(std::uint32_t key) const -> Page;

    auto covering(const Page& page, std::uint32_t level) const -> std::vector<Page>;

    auto closing(const Page& page) const -> std::uint32_t;

    auto needed(std::span<const Page> seen, std::uint32_t bias) const -> std::set<Page>;
};

struct Page_listing {
    std::vector<Material_listed> listed{};
    std::vector<std::uint32_t> slots{};
};

struct Page_slots {
    std::vector<std::optional<Page>> held{};
    std::vector<std::uint64_t> used{};
    std::map<Page, std::uint32_t> places{};

    static auto of(std::size_t count) -> Page_slots { return {.held = std::vector<std::optional<Page>>(count), .used = std::vector<std::uint64_t>(count)}; }

    auto take(const std::set<Page>& needed, std::uint64_t turn) -> std::vector<std::uint32_t>;

    auto listing(const Page_levels& levels, const std::set<Page>& needed, std::span<const std::uint32_t> objects) const -> Page_listing;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto page_record(const Page_levels& levels, const Page& page, std::uint32_t entry, std::uint32_t slot) -> Material_page;

}
