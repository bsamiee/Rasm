#include "materials/photograph.hpp"

#if !__has_feature(objc_arc)
#error "Reading photographs requires Objective-C ARC"
#endif

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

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

auto opened(const std::filesystem::path& folder, std::string_view map) -> std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>> {
    const auto holds = [map](const std::filesystem::directory_entry& entry) { return entry.path().stem() == map; };
    const auto files = std::filesystem::directory_iterator{folder}
                       | std::views::filter(holds)
                       | std::views::transform(&std::filesystem::directory_entry::path)
                       | std::ranges::to<std::vector<std::filesystem::path>>();
    const auto decoded = [&] {
        const std::unique_ptr<std::remove_pointer_t<CGImageSourceRef>, std::constant_wrapper<CFRelease>> source{CGImageSourceCreateWithURL(
            (__bridge CFURLRef)[NSURL fileURLWithPath:metal::ns_string(files.front().native())], nullptr)};
        return std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>>{source ? CGImageSourceCreateImageAtIndex(source.get(), 0U, nullptr) : nullptr};
    };
    return files.empty() ? std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>>{} : decoded();
}

auto sampled(CGImageRef image, bool encoded, float size, Extent extent) -> std::vector<std::array<float, 4>> {
    const std::unique_ptr<std::remove_pointer_t<CGColorSpaceRef>, std::constant_wrapper<CFRelease>> linear{CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB)};
    const std::unique_ptr<std::remove_pointer_t<CGColorSpaceRef>, std::constant_wrapper<CFRelease>> gray{CGColorSpaceCreateWithName(kCGColorSpaceLinearGray)};
    const std::unique_ptr<std::remove_pointer_t<CGColorSpaceRef>, std::constant_wrapper<CFRelease>> curve{CGColorSpaceCreateWithName(kCGColorSpaceSRGB)};
    const bool single = CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelMonochrome;
    const std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>> read{
        encoded ? (single ? CGImageRetain(image) : CGImageCreateCopyWithColorSpace(image, curve.get())) : CGImageCreateCopyWithColorSpace(image, single ? gray.get() : linear.get())
    };
    std::vector<std::array<float, 4>> pixels(extent.side * extent.side);
    const CGBitmapInfo layout = static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast) | static_cast<CGBitmapInfo>(kCGBitmapFloatComponents) | static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Host);
    const std::unique_ptr<std::remove_pointer_t<CGContextRef>, std::constant_wrapper<CFRelease>> context{CGBitmapContextCreate(
        pixels.data(), extent.side, extent.side, 32U, extent.side * sizeof(pixels.front()), linear.get(), layout)};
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

// --- [READING] -------------------------------------------------------------------------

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
        const auto color = opened(folder, "BaseColor");
        const auto roughness = opened(folder, "Roughness");
        const auto height = opened(folder, "Displacement");
        const auto relief = number(@"relief_m");
        const auto windows = [&] {
            const float native = stated ? size / static_cast<float>(CGImageGetWidth(color.get())) : std::numeric_limits<float>::infinity();
            const float shorter = size * std::min(1.0F, static_cast<float>(CGImageGetHeight(color.get())) / static_cast<float>(CGImageGetWidth(color.get())));
            const float depth = height ? relief.value_or(0.01F * size) / std::max(range_of(height.get()), 1.0e-6F) : 0.0F;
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
        return color ? std::expected<Photographed, std::string>{Photographed{.windows = windows(), .metric = relief ? 1.0F : 0.0F}}
                     : std::unexpected{std::format("{} holds no base color", folder.string())};
    }
}

// --- [REFERENCES] ----------------------------------------------------------------------

namespace {

constexpr std::size_t statistic_count = sizeof(Appearance) / sizeof(float);

static_assert(std::is_trivially_copyable_v<Appearance> && sizeof(Appearance) % sizeof(float) == 0U);

auto text_of(NSString* value) -> std::string { return {value.UTF8String, [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding]}; }

auto statistics_of(NSArray<id<NSObject>>* row) -> Appearance {
    const auto value = [row](std::size_t at) { return [row[at] isKindOfClass:NSNumber.class] ? static_cast<NSNumber*>(row[at]).floatValue : unmeasured; };
    std::array<float, statistic_count> values{};
    std::ranges::transform(std::views::indices(statistic_count), values.begin(), value);
    return std::bit_cast<Appearance>(values);
}

}

auto Reference_library::reference(const std::string& preset) const -> std::optional<Appearance> {
    const auto found = []<typename Held>(const std::map<std::string, Held>& listed, const std::string& name) static -> std::optional<const Held&> {
        const auto at = listed.find(name);
        return at != listed.end() ? std::optional<const Held&>{at->second} : std::nullopt;
    };
    return found(pairings, preset).and_then([&](const Pairing& pairing) {
        const auto shine = pairing.shine.and_then([&](const std::string& name) { return found(surfaces, name); });
        return found(surfaces, pairing.look).transform([&](const Appearance& look) { return trusted(look, shine); });
    });
}

auto read_references(const std::filesystem::path& file) -> std::expected<Reference_library, std::string> {
    @autoreleasepool {
        NSData* const bytes = [NSData dataWithContentsOfFile:metal::ns_string(file.native())];
        NSDictionary<NSString*, NSDictionary*>* const document = bytes != nil ? [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil] : nil;
        Reference_library found{};
        bool complete = document != nil;
        [document[@"surfaces"] enumerateKeysAndObjectsUsingBlock:[&](NSString* name, NSArray* row, BOOL*) {
            complete = complete && row.count == statistic_count;
            const auto told = [&] { return complete ? std::optional{std::pair{text_of(name), statistics_of(row)}} : std::nullopt; };
            found.surfaces.insert_range(told());
        }];
        [document[@"pairings"] enumerateKeysAndObjectsUsingBlock:[&](NSString* preset, NSArray<NSString*>* names, BOOL*) {
            found.pairings.emplace(text_of(preset), Pairing{.look = text_of(names[0]), .shine = names.count > 1U ? std::optional{text_of(names[1])} : std::nullopt});
        }];
        return complete ? std::expected<Reference_library, std::string>{std::move(found)} : std::unexpected{std::format("{} holds no statistics of this version", file.string())};
    }
}

auto write_references(const std::filesystem::path& file, const Reference_library& references) -> std::expected<void, std::string> {
    const auto number = [](float value) static { return std::isfinite(value) ? std::format("{:.4g}", value) : std::string{"null"}; };
    const auto row = [&](const Appearance& surface) {
        return std::bit_cast<std::array<float, statistic_count>>(surface) | std::views::transform(number) | std::views::join_with(',') | std::ranges::to<std::string>();
    };
    const auto surfaces = references.surfaces
                          | std::views::transform([&](const auto& held) { return std::format("    \"{}\": [{}]", held.first, row(held.second)); })
                          | std::views::join_with(std::string_view{",\n"})
                          | std::ranges::to<std::string>();
    const auto pairings =
        references.pairings
        | std::views::transform([](const auto& held) static {
              return std::format(
                  R"(    "{}": ["{}"{}])", held.first, held.second.look, held.second.shine.transform([](const std::string& shine) static { return std::format(", \"{}\"", shine); }).value_or(""));
          })
        | std::views::join_with(std::string_view{",\n"})
        | std::ranges::to<std::string>();
    const auto text = std::format("{{\n  \"pairings\": {{\n{}\n  }},\n  \"surfaces\": {{\n{}\n  }}\n}}\n", pairings, surfaces);
    const bool written = [metal::ns_string(text) writeToFile:metal::ns_string(file.native()) atomically:NO encoding:NSUTF8StringEncoding error:nil];
    return written ? std::expected<void, std::string>{} : std::unexpected{std::format("{} could not be written", file.string())};
}

}
