#pragma once

#include <concepts>
#include <expected>
#include <filesystem>
#include <memory>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>

#include "appearance.hxx"

namespace test::appearance {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr CGBitmapInfo float_bitmap =
    static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast) | static_cast<CGBitmapInfo>(kCGBitmapFloatComponents) | static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Host);

// --- [TYPES] ---------------------------------------------------------------------------

struct Photographed {
    std::vector<Window> windows;
    float metric;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::convertible_to<CFTypeRef> Reference>
auto owned(Reference created) {
    return std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>>{created};
}

auto photographed(const std::filesystem::path& folder) -> std::expected<Photographed, std::string>;

}
