#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <set>
#include <span>
#include <variant>
#include <vector>

#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/baking/domain.hpp"
#include "graphics/materials/baking/surveys.hpp"
#include "graphics/scheduling/queue.hpp"
#include "pages.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Page_map {
    MTLPixelFormat format;
    id<MTLTexture> _Nullable texture{};
    std::vector<bool> done{};
};

struct Page_measure {
    std::variant<Relief_sky_view, Relief_curvature> settings;
    Page_map map{.format = MTLPixelFormatRGBA16Float};

    auto answers(const Page_measure& other) const -> bool;
};

struct Survey_pages {
    std::optional<Page_map> heights{};
    std::vector<Page_measure> measures{};
    std::optional<std::size_t> sky{};
    std::vector<std::size_t> fields{};

    auto maps() -> std::vector<std::reference_wrapper<Page_map>>;
};

struct Page_tables {
    id<MTLBuffer> listed;
    id<MTLBuffer> slots;

    auto arguments(const Material_pages& table) const -> std::vector<scheduling::Argument>;
};

struct Relief_pages {
    Relief_pages(Recorder& into, const material_domain& domain)
        : recorder{into}, levels{domain} {}

    Recorder& recorder;
    Page_levels levels;
    Page_slots slots{};
    std::vector<Survey_pages> surveys{};
    std::set<Page> needed{};

    auto plan(const Surveys& measured, std::span<const std::optional<std::size_t>> same, bool surrounded) -> void;

    auto slot_bytes() const -> std::size_t;

    auto reserve(std::size_t count) -> void;

    auto choose(std::span<const Page> seen, std::uint64_t turn) -> void;

    auto tables(std::span<const std::uint32_t> objects) const -> Page_tables;

    auto unprepared(const Page_map& map) const -> std::vector<Page>;

    auto mark(Page_map& map, std::span<const Page> pages) const -> void;

    auto records(std::span<const Page> pages, std::span<const std::uint32_t> objects) const -> id<MTLBuffer>;

    auto measure(std::size_t survey, std::size_t measure, id<MTLBuffer> records, std::size_t count, const Page_tables& listed, id<MTLTexture> _Nullable mesh) const -> void;

    auto forget() -> void;

private:
    auto extent() const -> MTLSize;
    auto allocate() -> void;
};

}

#pragma clang assume_nonnull end
