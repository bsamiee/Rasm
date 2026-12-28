#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <objc/objc.h>

#include <compare>
#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <span>
#include <string>
#include <vector>

#include "graphics/materials/bake.h"
#include "graphics/materials/baking/steps.hpp"
#include "graphics/materials/baking/surveys.hpp"
#include "graphics/scheduling/queue.hpp"
#include "pages.h"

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

    Material_pages table{};

    auto at(std::uint32_t level) const [[clang::lifetimebound]] -> const Material_level& { return std::span{table.level}[level]; }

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

struct Relief_pages {
    Relief_pages(Recorder& into, const material_domain& domain)
        : recorder{into}, levels{domain} {}

    Recorder& recorder;
    Page_levels levels;
    std::vector<Survey_pages> surveys{};

    auto count() const -> std::size_t { return slots_.size(); }

    auto slot_bytes() const -> std::size_t;

    auto plan(const Surveys& measured, std::span<const std::optional<std::size_t>> same, bool surrounded) -> void;

    auto reserve(std::size_t count) -> void;

    auto choose(std::span<const Page> seen, std::span<const std::uint32_t> objects, std::uint64_t turn) -> void;

    auto arguments(float bias) const -> std::vector<scheduling::Argument>;

    auto unprepared(const Page_map& map) const -> std::vector<Page>;

    auto records(std::span<const Page> pages, std::span<const std::uint32_t> objects) const -> id<MTLBuffer>;

    auto measure(std::size_t survey, std::size_t map, id<MTLBuffer> records, std::size_t pages, id<MTLTexture> _Nullable mesh) const -> void;

    auto mark(Page_map& map, std::span<const Page> pages) const -> void;

    auto forget() -> void;

private:
    struct Slot {
        std::optional<Page> held{};
        std::uint64_t used{};
    };

    auto allocate() -> void;
    auto list(std::span<const std::uint32_t> objects) -> void;

    std::vector<Slot> slots_{};
    std::map<Page, std::uint32_t> places_{};
    std::set<Page> needed_{};
    id<MTLBuffer> _Nullable listed_{};
    id<MTLBuffer> _Nullable numbers_{};
};

}

#pragma clang assume_nonnull end
