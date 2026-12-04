#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#if defined(__has_feature) && __has_feature(modules)
@import SPI.AppKit;
@import SPI.HIServices;
#else
#import <AppKit.h>
#import <HIServices.h>
#endif
#include <ptrcheck.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Sha256Digest = std::array<std::uint8_t, CC_SHA256_DIGEST_LENGTH>;
using CursorNames = std::flat_map<Sha256Digest, std::string>;

enum class CursorKind : std::uint8_t {
    Global,
    System,
    Core,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float luma_r = 0.2126F;
constexpr float luma_g = 0.7152F;
constexpr float luma_b = 0.0722F;
constexpr simd_uchar16 all_lanes = {0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU};

// --- [MODELS] --------------------------------------------------------------------------

struct CursorBitmap {
    CGPoint hot_spot;
    CGSize size;
    Sha256Digest digest;
};

struct CachedCursor {
    CursorBitmap bitmap;
    std::optional<std::string> system_name;
    int seed;
};

struct CursorCatalog {
    std::optional<CachedCursor> shown;
    std::flat_map<std::optional<std::uint32_t>, CursorNames> scales;
    std::vector<std::byte> scratch;
};

struct CoreCursorEntry {
    std::string name;
    NSInteger type;
};

struct NamedCursorEntry {
    std::string_view name;
    NSCursor* (*make)();
};

struct FramePositionEntry {
    std::string_view edge;
    NSCursorFrameResizePosition position;
};

struct FrameDirectionEntry {
    std::string_view label;
    NSCursorFrameResizeDirections directions;
};

struct PixelLayout {
    std::uint8_t r;
    std::uint8_t g;
    std::uint8_t b;
    std::uint8_t a;
};

struct DirectFormat {
    simd_uchar16 lane_mask;
    std::size_t row_length;
};

struct LumaRange {
    simd_float4 low;
    simd_float4 high;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Raster {
public:
    static auto direct(std::size_t row_length, CGImageRef image) noexcept -> std::optional<Raster> {
        const std::size_t row_bytes = CGImageGetBytesPerRow(image);
        const std::size_t height = CGImageGetHeight(image);
        if (row_bytes < row_length) {
            return std::nullopt;
        }
        ca::CfRef<CFDataRef> data{CGDataProviderCopyData(CGImageGetDataProvider(image))};
        if (!data || ca::bytes_of(data.get()).size() < ((height - 1U) * row_bytes) + row_length) {
            return std::nullopt;
        }
        return Raster{std::move(data), row_bytes, row_length, height};
    }

    static auto decoded(CGImageRef image) noexcept -> std::optional<Raster> {
        const std::size_t width = CGImageGetWidth(image);
        const std::size_t height = CGImageGetHeight(image);
        const std::size_t row_bytes = width * 4U;
        ca::CfRef<CFMutableDataRef> data{CFDataCreateMutable(kCFAllocatorDefault, 0)};
        if (!data) {
            return std::nullopt;
        }
        CFDataSetLength(data.get(), static_cast<CFIndex>(row_bytes * height));
        vImage_Buffer buffer{.data = CFDataGetMutableBytePtr(data.get()), .height = height, .width = width, .rowBytes = row_bytes};
        vImage_CGImageFormat format{
            .bitsPerComponent = 8U,
            .bitsPerPixel = 32U,
            .colorSpace = nullptr,
            .bitmapInfo = static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedLast) | kCGBitmapByteOrder32Big,
            .version = 0U,
            .decode = nullptr,
            .renderingIntent = kCGRenderingIntentDefault,
        };
        if (vImageBuffer_InitWithCGImage(&buffer, &format, nullptr, image, kvImageNoAllocate) != kvImageNoError) {
            return std::nullopt;
        }
        return Raster{ca::CfRef<CFDataRef>{data.release()}, row_bytes, row_bytes, height};
    }

    auto rows() const noexcept {
        return std::views::iota(std::size_t{0U}, height_) | std::views::transform([bytes = ca::bytes_of(data_.get()), row_bytes = row_bytes_, row_length = row_length_](std::size_t row) noexcept {
                   return bytes.subspan(row * row_bytes, row_length);
               });
    }

private:
    Raster(ca::CfRef<CFDataRef> data, std::size_t row_bytes, std::size_t row_length, std::size_t height) noexcept
        : data_{std::move(data)}, row_bytes_{row_bytes}, row_length_{row_length}, height_{height} {}

    ca::CfRef<CFDataRef> data_;
    std::size_t row_bytes_;
    std::size_t row_length_;
    std::size_t height_;
};

struct Rgba8 {
    Raster raster;
    PixelLayout layout;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto named_cursors = std::to_array<NamedCursorEntry>({
    NamedCursorEntry{.name = "arrowCursor", .make = [] -> NSCursor* { return NSCursor.arrowCursor; }},
    NamedCursorEntry{.name = "crosshairCursor", .make = [] -> NSCursor* { return NSCursor.crosshairCursor; }},
    NamedCursorEntry{.name = "disappearingItemCursor", .make = [] -> NSCursor* { return NSCursor.disappearingItemCursor; }},
    NamedCursorEntry{.name = "operationNotAllowedCursor", .make = [] -> NSCursor* { return NSCursor.operationNotAllowedCursor; }},
    NamedCursorEntry{.name = "dragLinkCursor", .make = [] -> NSCursor* { return NSCursor.dragLinkCursor; }},
    NamedCursorEntry{.name = "dragCopyCursor", .make = [] -> NSCursor* { return NSCursor.dragCopyCursor; }},
    NamedCursorEntry{.name = "contextualMenuCursor", .make = [] -> NSCursor* { return NSCursor.contextualMenuCursor; }},
    NamedCursorEntry{.name = "pointingHandCursor", .make = [] -> NSCursor* { return NSCursor.pointingHandCursor; }},
    NamedCursorEntry{.name = "closedHandCursor", .make = [] -> NSCursor* { return NSCursor.closedHandCursor; }},
    NamedCursorEntry{.name = "openHandCursor", .make = [] -> NSCursor* { return NSCursor.openHandCursor; }},
    NamedCursorEntry{.name = "IBeamCursor", .make = [] -> NSCursor* { return NSCursor.IBeamCursor; }},
    NamedCursorEntry{.name = "IBeamCursorForVerticalLayout", .make = [] -> NSCursor* { return NSCursor.IBeamCursorForVerticalLayout; }},
    NamedCursorEntry{.name = "zoomInCursor", .make = [] -> NSCursor* { return NSCursor.zoomInCursor; }},
    NamedCursorEntry{.name = "zoomOutCursor", .make = [] -> NSCursor* { return NSCursor.zoomOutCursor; }},
    NamedCursorEntry{.name = "columnResizeCursor", .make = [] -> NSCursor* { return NSCursor.columnResizeCursor; }},
    NamedCursorEntry{.name = "rowResizeCursor", .make = [] -> NSCursor* { return NSCursor.rowResizeCursor; }},
});

constexpr auto frame_positions = std::to_array<FramePositionEntry>({
    FramePositionEntry{.edge = "top", .position = NSCursorFrameResizePositionTop},
    FramePositionEntry{.edge = "left", .position = NSCursorFrameResizePositionLeft},
    FramePositionEntry{.edge = "bottom", .position = NSCursorFrameResizePositionBottom},
    FramePositionEntry{.edge = "right", .position = NSCursorFrameResizePositionRight},
    FramePositionEntry{.edge = "topLeft", .position = NSCursorFrameResizePositionTopLeft},
    FramePositionEntry{.edge = "topRight", .position = NSCursorFrameResizePositionTopRight},
    FramePositionEntry{.edge = "bottomLeft", .position = NSCursorFrameResizePositionBottomLeft},
    FramePositionEntry{.edge = "bottomRight", .position = NSCursorFrameResizePositionBottomRight},
});

constexpr auto frame_directions = std::to_array<FrameDirectionEntry>({
    FrameDirectionEntry{.label = "inward", .directions = NSCursorFrameResizeDirectionsInward},
    FrameDirectionEntry{.label = "outward", .directions = NSCursorFrameResizeDirectionsOutward},
    FrameDirectionEntry{.label = "inward outward", .directions = NSCursorFrameResizeDirectionsAll},
});

auto read_cursor_bitmap(int connection, CursorKind kind, int identifier, std::vector<std::byte>& scratch) noexcept -> std::optional<CursorBitmap> {
    int length = 0;
    CGError sized = kCGErrorFailure;
    switch (kind) {
    case CursorKind::Global:
        sized = SLSGetGlobalCursorDataSize(connection, &length);
        break;
    case CursorKind::System:
        sized = SLSGetSystemDefinedCursorDataSize(connection, identifier, &length);
        break;
    case CursorKind::Core:
        sized = CoreCursorGetDataSize(connection, identifier, &length);
        break;
    }
    if (sized != kCGErrorSuccess || length <= 0) {
        return std::nullopt;
    }
    scratch.resize(static_cast<std::size_t>(length));
    int row_bytes = 0;
    int depth = 0;
    int components = 0;
    int bits = 0;
    int frames = 0;
    int duration = 0;
    CGRect bounds = CGRectZero;
    CGPoint hot_spot = CGPointZero;
    CGError read = kCGErrorFailure;
    switch (kind) {
    case CursorKind::Global:
        read = SLSGetGlobalCursorData(connection, scratch.data(), &length, &row_bytes, &bounds, &hot_spot, &depth, &components, &bits);
        break;
    case CursorKind::System:
        read = SLSGetSystemDefinedCursorData(connection, identifier, scratch.data(), &length, &row_bytes, &bounds, &hot_spot, &depth, &components, &bits);
        break;
    case CursorKind::Core:
        read = CoreCursorGetData(connection, identifier, scratch.data(), &length, &row_bytes, &bounds.size, &hot_spot, &depth, &components, &bits, &frames, &duration);
        break;
    }
    if (read != kCGErrorSuccess || length <= 0) {
        return std::nullopt;
    }
    Sha256Digest digest{};
    CC_SHA256(scratch.data(), static_cast<CC_LONG>(std::min(static_cast<std::size_t>(length), scratch.size())), digest.data());
    return CursorBitmap{.hot_spot = hot_spot, .size = bounds.size, .digest = digest};
}

auto build_cursor_names(int connection, std::vector<std::byte>& scratch) noexcept -> CursorNames {
    auto system = std::views::iota(0)
                  | std::views::transform([](int id) noexcept { return std::pair{id, SLSCursorNameForSystemCursor(id)}; })
                  | std::views::take_while([](const auto& named) noexcept { return named.second != nullptr; })
                  | std::views::transform([connection, &scratch](const auto& named) noexcept -> std::optional<CursorNames::value_type> {
                        const auto bitmap = read_cursor_bitmap(connection, CursorKind::System, named.first, scratch);
                        return bitmap ? std::optional{CursorNames::value_type{bitmap->digest, std::string{named.second}}} : std::nullopt;
                    })
                  | std::ranges::to<std::vector>()
                  | std::views::filter([](const std::optional<CursorNames::value_type>& entry) noexcept { return entry.has_value(); })
                  | std::views::transform([](const std::optional<CursorNames::value_type>& entry) noexcept { return *entry; })
                  | std::ranges::to<std::vector>();
    std::ranges::sort(system, {}, &CursorNames::value_type::first);
    std::vector<CoreCursorEntry> core_types;
    std::flat_set<NSInteger> seen_types;
    const auto record_core = [&core_types, &seen_types](NSCursor* cursor, std::string name) {
        const NSInteger type = [cursor _coreCursorType];
        if (type != NSNotFound && seen_types.insert(type).second) {
            core_types.push_back(CoreCursorEntry{.name = std::move(name), .type = type});
        }
    };
    for (const NamedCursorEntry entry : named_cursors) {
        record_core(entry.make(), std::string{entry.name});
    }
    record_core([NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsLeft], "columnResizeCursor left");
    record_core([NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsRight], "columnResizeCursor right");
    record_core([NSCursor rowResizeCursorInDirections:NSVerticalDirectionsUp], "rowResizeCursor up");
    record_core([NSCursor rowResizeCursorInDirections:NSVerticalDirectionsDown], "rowResizeCursor down");
    for (const FramePositionEntry edge : frame_positions) {
        for (const FrameDirectionEntry dir : frame_directions) {
            std::string label = "frameResizeCursor ";
            label.append(edge.edge);
            label.push_back(' ');
            label.append(dir.label);
            record_core([NSCursor frameResizeCursorFromPosition:edge.position inDirections:dir.directions], std::move(label));
        }
    }
    CursorNames names;
    for (const CoreCursorEntry& entry : core_types) {
        if (const auto bitmap = read_cursor_bitmap(connection, CursorKind::Core, static_cast<int>(entry.type), scratch)) {
            names.try_emplace(bitmap->digest, entry.name);
        }
    }
    names.insert_range(system
                       | std::views::chunk_by([](const auto& left, const auto& right) noexcept { return left.first == right.first; })
                       | std::views::filter([](const auto& named) noexcept { return std::ranges::distance(named) == 1; })
                       | std::views::transform([](const auto& named) noexcept { return named.front(); }));
    return names;
}

auto identify_cursor(CursorCatalog catalog) noexcept -> CursorCatalog {
    const int seed = SLSCurrentCursorSeed();
    if (catalog.shown && catalog.shown->seed == seed) {
        return catalog;
    }
    const int connection = SLSMainConnectionID();
    const std::optional<CursorBitmap> bitmap = read_cursor_bitmap(connection, CursorKind::Global, 0, catalog.scratch);
    if (!bitmap || SLSCurrentCursorSeed() != seed) {
        catalog.shown = std::nullopt;
        return catalog;
    }
    float scale = 0.0F;
    const std::optional<std::uint32_t> scale_key = SLSGetCursorScale(connection, &scale) == kCGErrorSuccess ? std::optional{std::bit_cast<std::uint32_t>(scale)} : std::nullopt;
    const auto names = [&catalog, connection, scale_key] noexcept {
        const auto found = catalog.scales.find(scale_key);
        return found != catalog.scales.end() ? found : catalog.scales.emplace(scale_key, build_cursor_names(connection, catalog.scratch)).first;
    }();
    const auto named = names->second.find(bitmap->digest);
    catalog.shown = CachedCursor{.bitmap = *bitmap, .system_name = named != names->second.end() ? std::optional{named->second} : std::nullopt, .seed = seed};
    return catalog;
}

auto color_spaces_equal(CGColorSpaceRef _Nullable left, CGColorSpaceRef _Nullable right) noexcept -> bool {
    if (left == right) {
        return true;
    }
    return left != nullptr && right != nullptr && CFEqual(left, right) != 0U;
}

auto direct_rgba8_layout(CGImageRef image) noexcept -> std::optional<PixelLayout> {
    const CGBitmapInfo info = CGImageGetBitmapInfo(image);
    if ((info & kCGBitmapFloatComponents) != 0U || CGImageGetBitsPerComponent(image) != 8U || CGImageGetBitsPerPixel(image) != 32U) {
        return std::nullopt;
    }
    const CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    const CGBitmapInfo order = info & kCGBitmapByteOrderMask;
    const bool big_order = order == kCGBitmapByteOrderDefault || order == kCGBitmapByteOrder32Big;
    const bool little_order = order == kCGBitmapByteOrder32Little;
    if (!big_order && !little_order) {
        return std::nullopt;
    }
    const bool alpha_last = alpha == kCGImageAlphaPremultipliedLast || alpha == kCGImageAlphaNoneSkipLast;
    const bool alpha_first = alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaNoneSkipFirst;
    if (big_order && alpha_last) {
        return PixelLayout{.r = 0U, .g = 1U, .b = 2U, .a = 3U};
    }
    if (big_order && alpha_first) {
        return PixelLayout{.r = 1U, .g = 2U, .b = 3U, .a = 0U};
    }
    if (little_order && alpha_first) {
        return PixelLayout{.r = 2U, .g = 1U, .b = 0U, .a = 3U};
    }
    if (little_order && alpha_last) {
        return PixelLayout{.r = 3U, .g = 2U, .b = 1U, .a = 0U};
    }
    return std::nullopt;
}

constexpr auto alpha_lanes(std::uint8_t alpha_offset) noexcept -> simd_uchar16 {
    return alpha_offset == 0U ? simd_uchar16{0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U}
                              : simd_uchar16{0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU};
}

auto direct_format(CGImageRef first, CGImageRef second, CGImageRef after) noexcept -> std::optional<DirectFormat> {
    const std::size_t bits = CGImageGetBitsPerPixel(after);
    const CGBitmapInfo info = CGImageGetBitmapInfo(after);
    const CGColorSpaceRef _Nullable space = CGImageGetColorSpace(after);
    const auto shares = [bits, info, space](CGImageRef image) noexcept {
        return CGImageGetBitsPerPixel(image) == bits && CGImageGetBitmapInfo(image) == info && color_spaces_equal(CGImageGetColorSpace(image), space);
    };
    const CGImageAlphaInfo alpha = CGImageGetAlphaInfo(after);
    const bool skip_alpha = alpha == kCGImageAlphaNoneSkipFirst || alpha == kCGImageAlphaNoneSkipLast;
    const auto layout = skip_alpha ? direct_rgba8_layout(after) : std::nullopt;
    if (bits < 8U || bits % 8U != 0U || !shares(first) || !shares(second) || (skip_alpha && !layout)) {
        return std::nullopt;
    }
    return DirectFormat{.lane_mask = layout.transform([](PixelLayout found) noexcept { return ~alpha_lanes(found.a); }).value_or(all_lanes), .row_length = CGImageGetWidth(after) * (bits / 8U)};
}

auto vector_chunks(std::span<const std::byte> bytes) noexcept {
    return std::views::iota(std::size_t{0U}, (bytes.size() + sizeof(simd_uchar16) - 1U) / sizeof(simd_uchar16))
           | std::views::transform([bytes](std::size_t chunk) noexcept { return bytes.subspan(chunk * sizeof(simd_uchar16)) | std::views::take(sizeof(simd_uchar16)); });
}

auto load_u8x16(std::span<const std::byte> chunk) noexcept -> simd_uchar16 {
    std::array<std::byte, sizeof(simd_uchar16)> lanes{};
    std::ranges::copy(chunk | std::views::take(lanes.size()), lanes.begin());
    return std::bit_cast<simd_uchar16>(lanes);
}

auto luma4(PixelLayout layout, std::span<const std::byte> pixels) noexcept -> simd_float4 {
    const std::size_t last = (pixels.size() / 4U) - 1U;
    const auto component = [pixels, last](std::size_t pixel, std::uint8_t offset) noexcept { return static_cast<float>(std::to_integer<std::uint8_t>(pixels[(std::min(pixel, last) * 4U) + offset])); };
    const auto channel = [&component](std::uint8_t offset) noexcept { return simd_make_float4(component(0U, offset), component(1U, offset), component(2U, offset), component(3U, offset)); };
    return (channel(layout.r) * luma_r) + (channel(layout.g) * luma_g) + (channel(layout.b) * luma_b);
}

auto rows_changed(const Raster& first, const Raster& second, const Raster& after, simd_uchar16 lane_mask) noexcept -> bool {
    auto vectors = std::views::zip(first.rows(), second.rows(), after.rows())
                   | std::views::transform([](const auto& rows) noexcept {
                         const auto& [row0, row1, row2] = rows;
                         return std::views::zip(
                             vector_chunks(row0) | std::views::transform(load_u8x16), vector_chunks(row1) | std::views::transform(load_u8x16), vector_chunks(row2) | std::views::transform(load_u8x16));
                     })
                   | std::views::join;
    return std::ranges::any_of(vectors, [lane_mask](const auto& lanes) noexcept {
        const auto& [v0, v1, v2] = lanes;
        return simd_any((((v0 ^ v1) & lane_mask) == 0U) & (((v1 ^ v2) & lane_mask) != 0U));
    });
}

template <typename Read>
auto read_changed(CGImageRef first, CGImageRef second, CGImageRef after, Read read, simd_uchar16 lane_mask) noexcept -> std::optional<bool> {
    const std::optional<Raster> read_first = read(first);
    const std::optional<Raster> read_second = read_first ? read(second) : std::nullopt;
    const std::optional<Raster> read_after = read_second ? read(after) : std::nullopt;
    return read_first && read_second && read_after ? std::optional{rows_changed(*read_first, *read_second, *read_after, lane_mask)} : std::nullopt;
}

auto rgba8(CGImageRef image) noexcept -> std::optional<Rgba8> {
    return direct_rgba8_layout(image)
        .and_then([image](PixelLayout layout) noexcept {
            return Raster::direct(CGImageGetWidth(image) * 4U, image).transform([layout](Raster raster) noexcept { return Rgba8{.raster = std::move(raster), .layout = layout}; });
        })
        .or_else([image] noexcept {
            return Raster::decoded(image).transform([](Raster raster) noexcept { return Rgba8{.raster = std::move(raster), .layout = PixelLayout{.r = 0U, .g = 1U, .b = 2U, .a = 3U}}; });
        });
}

auto region_contrast(const Rgba8& pixels, CGRect bounds, CGRect region) noexcept -> float {
    const CGRect covered = CGRectIntegral(CGRectIntersection(region, bounds));
    if (CGRectIsEmpty(region) || !std::isfinite(region.origin.x) || !std::isfinite(region.origin.y) || !std::isfinite(region.size.width) || !std::isfinite(region.size.height)
        || CGRectIsEmpty(covered)) {
        return 0.0F;
    }
    const auto first = static_cast<std::size_t>(CGRectGetMinX(covered)) * 4U;
    const auto length = static_cast<std::size_t>(CGRectGetWidth(covered)) * 4U;
    auto lumas = pixels.raster.rows()
                 | std::views::drop(static_cast<std::size_t>(CGRectGetMinY(covered)))
                 | std::views::take(static_cast<std::size_t>(CGRectGetHeight(covered)))
                 | std::views::transform([first, length, layout = pixels.layout](std::span<const std::byte> row) noexcept {
                       return vector_chunks(row.subspan(first, length)) | std::views::transform(std::bind_front(luma4, layout));
                   })
                 | std::views::join;
    const LumaRange range = std::ranges::fold_left(lumas,
                                                   LumaRange{.low = simd_float4{255.0F, 255.0F, 255.0F, 255.0F}, .high = simd_float4{0.0F, 0.0F, 0.0F, 0.0F}},
                                                   [](LumaRange held, simd_float4 luma) noexcept { return LumaRange{.low = simd_min(held.low, luma), .high = simd_max(held.high, luma)}; });
    return (simd_reduce_max(range.high) - simd_reduce_min(range.low)) / 255.0F;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

@interface CACursorCatalog ()
@property (nonatomic, readonly) std::shared_ptr<CursorCatalog> catalog;
@end

@implementation CACursorCatalog

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _catalog = std::make_shared<CursorCatalog>();
    }
    return self;
}

- (void)identifySystem:(void(CF_NOESCAPE ^)(NSString* name))on_system custom:(void(CF_NOESCAPE ^)(NSData* digest, CGPoint hot_spot, CGSize size))on_custom {
    @autoreleasepool {
        CursorCatalog& catalog = *self.catalog;
        catalog = identify_cursor(std::move(catalog));
        if (!catalog.shown) {
            return;
        }
        const CachedCursor& shown = *catalog.shown;
        NSString* const name = shown.system_name ? [[NSString alloc] initWithBytes:shown.system_name->data() length:shown.system_name->size() encoding:NSUTF8StringEncoding] : nil;
        if (name != nil) {
            on_system(name);
        } else {
            on_custom([NSData dataWithBytes:shown.bitmap.digest.data() length:shown.bitmap.digest.size()], shown.bitmap.hot_spot, shown.bitmap.size);
        }
    }
}

@end

extern "C" bool ca_images_changed(CGImageRef first, CGImageRef second, CGImageRef after) noexcept {
    const std::size_t width = CGImageGetWidth(after);
    const std::size_t height = CGImageGetHeight(after);
    if (CGImageGetWidth(first) != width || CGImageGetHeight(first) != height || CGImageGetWidth(second) != width || CGImageGetHeight(second) != height) {
        return true;
    }
    if (width == 0U || height == 0U) {
        return false;
    }
    return direct_format(first, second, after)
        .and_then([first, second, after](DirectFormat format) noexcept { return read_changed(first, second, after, std::bind_front(Raster::direct, format.row_length), format.lane_mask); })
        .or_else([first, second, after] noexcept { return read_changed(first, second, after, Raster::decoded, all_lanes); })
        .value_or(true);
}

extern "C" void ca_image_region_contrasts(CGImageRef image,
                                          size_t count,
                                          const CGRect* __counted_by(count) __attribute__((noescape)) regions,
                                          float* __counted_by(count) __attribute__((noescape)) contrasts) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span<const CGRect> areas{regions, count};
    const std::span<float> results{contrasts, count};
#pragma clang unsafe_buffer_usage end
    std::ranges::fill(results, 0.0F);
    const CGRect bounds = CGRectMake(0.0, 0.0, static_cast<CGFloat>(CGImageGetWidth(image)), static_cast<CGFloat>(CGImageGetHeight(image)));
    if (const std::optional<Rgba8> pixels = areas.empty() || CGRectIsEmpty(bounds) ? std::nullopt : rgba8(image)) {
        std::ranges::transform(areas, results.begin(), std::bind_front(region_contrast, std::cref(*pixels), bounds));
    }
}
