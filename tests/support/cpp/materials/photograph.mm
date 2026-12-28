#include "photograph.hpp"

#if !__has_feature(objc_arc)
#error "Reading photographs requires Objective-C ARC"
#endif

#include <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <string_view>
#include <type_traits>
#include <utility>

#include "metal/compute.hpp"

namespace test::appearance {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    int texel;
    std::size_t side;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Reference>
auto owned(Reference created) -> std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>> {
    return std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>>{created};
}

auto opened(const std::filesystem::path& folder, std::string_view map) {
    const auto holds = [map](const std::filesystem::directory_entry& entry) { return entry.path().stem() == map; };
    const auto file = std::ranges::find_if(std::filesystem::directory_iterator{folder}, holds);
    const auto source =
        owned(file == std::filesystem::directory_iterator{} ? nullptr : CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:metal::ns_string(file->path().native())], nullptr));
    return owned(source ? CGImageSourceCreateImageAtIndex(source.get(), 0U, nullptr) : nullptr);
}

auto sampled(CGImageRef image, bool encoded, float size, Extent extent) -> std::vector<std::array<float, 4>> {
    const auto linear = owned(CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB));
    const auto gray = owned(CGColorSpaceCreateWithName(kCGColorSpaceLinearGray));
    const auto curve = owned(CGColorSpaceCreateWithName(kCGColorSpaceSRGB));
    const bool single = CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelMonochrome;
    const auto read = owned(encoded && single ? CGImageRetain(image) : CGImageCreateCopyWithColorSpace(image, encoded ? curve.get() : single ? gray.get() : linear.get()));
    std::vector<std::array<float, 4>> pixels(extent.side * extent.side);
    const CGBitmapInfo layout = static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast) | static_cast<CGBitmapInfo>(kCGBitmapFloatComponents) | static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Host);
    const auto context = owned(CGBitmapContextCreate(pixels.data(), extent.side, extent.side, 32U, extent.side * sizeof(pixels.front()), linear.get(), layout));
    const double width = double(size) / std::exp2(extent.texel);
    const double height = width * double(CGImageGetHeight(image)) / double(CGImageGetWidth(image));
    CGContextSetInterpolationQuality(context.get(), kCGInterpolationHigh);
    CGContextDrawImage(context.get(), CGRectMake(0.0, double(extent.side) - height, width, height), read.get());
    return pixels;
}

auto range_of(CGImageRef image) -> float {
    constexpr Extent whole{.texel = -9, .side = 512U};
    const float longer = std::max(1.0F, static_cast<float>(CGImageGetWidth(image)) / static_cast<float>(CGImageGetHeight(image)));
    const auto levels = sampled(image, false, longer, whole) | std::views::transform([](const auto& pixel) static { return pixel[0]; }) | std::ranges::to<std::vector>();
    return std::ranges::max(levels) - std::ranges::min(levels);
}

}

// --- [READING]

auto photographed(const std::filesystem::path& folder) -> std::expected<Photographed, std::string> {
    @autoreleasepool {
        NSData* const bytes = [NSData dataWithContentsOfFile:metal::ns_string((folder / "source.json").native())];
        NSDictionary* const source = bytes != nil ? [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil] : nil;
        const auto number = [source](NSString* key) {
            const id<NSObject> value = source[key];
            const id<NSObject> first = [value isKindOfClass:NSArray.class] ? static_cast<NSArray*>(value).firstObject : value;
            return [first isKindOfClass:NSNumber.class] ? std::optional{static_cast<NSNumber*>(first).floatValue} : std::nullopt;
        };
        const auto stated = number(@"width_m").or_else([&] { return number(@"size_m"); });
        const float size = stated.value_or(1.0F);
        const auto color = opened(folder, "Base Color");
        const auto roughness = opened(folder, "Roughness");
        const auto height = opened(folder, "Height");
        const auto relief = number(@"height_scale_m");
        const auto windows = [&] {
            const float native = stated ? size / static_cast<float>(CGImageGetWidth(color.get())) : std::numeric_limits<float>::infinity();
            const float shorter = size * std::min(1.0F, static_cast<float>(CGImageGetHeight(color.get())) / static_cast<float>(CGImageGetWidth(color.get())));
            const float depth = height && !relief ? 0.01F * size / std::max(range_of(height.get()), 1.0e-6F) : relief.value_or(0.0F);
            return std::array{-12, -9} | std::views::transform([&](int texel) {
                const auto fitting = std::floor(std::log2(shorter / std::exp2(static_cast<float>(texel))));
                const Extent extent{.texel = texel, .side = std::size_t{1U} << static_cast<unsigned>(std::clamp(fitting, 5.0F, 10.0F))};
                Window window{.texel = texel, .resolved = native, .side = extent.side, .color = sampled(color.get(), true, size, extent), .height = {}};
                const auto gloss = roughness ? sampled(roughness.get(), false, size, extent) : std::vector(extent.side * extent.side, std::array{0.5F, 0.5F, 0.5F, 0.5F});
                std::ranges::for_each(std::views::indices(window.color.size()), [&](std::size_t at) { window.color[at][3] = gloss[at][0]; });
                const auto rise = height ? sampled(height.get(), false, size, extent) : std::vector<std::array<float, 4>>{};
                window.height = rise | std::views::transform([depth](const auto& pixel) { return pixel[0] * depth; }) | std::ranges::to<std::vector>();
                return window;
            }) | std::ranges::to<std::vector>();
        };
        return color ? std::expected<Photographed, std::string>{Photographed{.windows = windows(), .metric = height && relief ? 1.0F : 0.0F}}
                     : std::unexpected{std::format("{} holds no base color", folder.string())};
    }
}

}
