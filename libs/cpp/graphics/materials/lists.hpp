#pragma once

#ifdef __OBJC__
#import <Metal/MTLBuffer.h>
#import <Metal/MTLDevice.h>
#endif

#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <span>
#include <string>
#include <vector>

#include "catalog.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/lowering.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Record_blocks {
    std::deque<std::vector<std::byte>> own{};
    std::vector<std::span<const std::byte>> blocks{};
    std::vector<std::size_t> starts{};
    std::vector<List_link> links{};
    std::vector<Address> guides{};

    auto place(const Address& at) const -> std::size_t { return starts[at.list] + at.offset; }

    auto size() const -> std::size_t { return starts.back(); }

    auto arranged() && -> Record_blocks;

    auto write(std::span<std::byte> contents, std::uint64_t address) const -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto settled(const field_graph& fields, std::span<const field_control> controls, Record_bytes record) -> Record_bytes;

auto blocks_of(const Definition& definition, const Record_bytes& record [[clang::lifetimebound]], const std::string& place) -> std::expected<Record_blocks, scheduling::Failure>;

#ifdef __OBJC__
auto linked(id<MTLDevice> device, const Record_bytes& record, const Record_blocks& blocks) -> std::expected<id<MTLBuffer>, scheduling::Failure>;
#endif

}

#pragma clang assume_nonnull end
