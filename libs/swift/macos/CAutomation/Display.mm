#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <flat_map>
#include <flat_set>
#include <memory>
#include <mutex>
#include <optional>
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
using CursorCatalog = std::flat_map<Sha256Digest, std::string>;

enum class CursorKind : std::uint8_t {
    Global,
    System,
    Core,
};

// --- [MODELS] --------------------------------------------------------------------------

struct CursorBitmap {
    CGPoint hot_spot;
    CGSize size;
    Sha256Digest digest;
};

struct CachedCursor {
    std::string system_name;
    CGPoint hot_spot;
    CGSize size;
    Sha256Digest digest;
    int seed = 0;
    bool is_system = false;
    bool valid = false;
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

// --- [SERVICES] ------------------------------------------------------------------------

class VImageBuffer {
public:
    VImageBuffer() noexcept = default;
    VImageBuffer(const VImageBuffer&) = delete("owns vImage pixel buffer");
    VImageBuffer(VImageBuffer&&) = delete("owns vImage pixel buffer");
    auto operator=(const VImageBuffer&) -> VImageBuffer& = delete("owns vImage pixel buffer");
    auto operator=(VImageBuffer&&) -> VImageBuffer& = delete("owns vImage pixel buffer");

    ~VImageBuffer() { std::free(buffer_.data); }

    auto decode_rgba8(CGImageRef image) noexcept -> bool {
        std::free(std::exchange(buffer_.data, nullptr));
        buffer_ = vImage_Buffer{};
        vImage_CGImageFormat format{
            .bitsPerComponent = 8U,
            .bitsPerPixel = 32U,
            .colorSpace = nullptr,
            .bitmapInfo = static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedLast) | kCGBitmapByteOrder32Big,
            .version = 0U,
            .decode = nullptr,
            .renderingIntent = kCGRenderingIntentDefault,
        };
        return vImageBuffer_InitWithCGImage(&buffer_, &format, nullptr, image, kvImageNoFlags) == kvImageNoError;
    }

    auto raw() const noexcept -> const vImage_Buffer& { return buffer_; }

private:
    vImage_Buffer buffer_{};
};

class CursorStore {
public:
    CursorStore() noexcept = default;
    CursorStore(const CursorStore&) = delete("cursor store owns its mutex");
    CursorStore(CursorStore&&) = delete("cursor store owns its mutex");
    auto operator=(const CursorStore&) -> CursorStore& = delete("cursor store owns its mutex");
    auto operator=(CursorStore&&) -> CursorStore& = delete("cursor store owns its mutex");
    ~CursorStore() = default;

    __attribute__((locks_excluded(mutex_))) auto cached_for_seed(int seed) const noexcept -> std::optional<CachedCursor> {
        const std::scoped_lock lock{mutex_};
        if (cached_.valid && cached_.seed == seed) {
            return cached_;
        }
        return std::nullopt;
    }

    __attribute__((locks_excluded(mutex_))) auto catalog_for(std::uint32_t scale_key) const noexcept -> std::shared_ptr<const CursorCatalog> {
        const std::scoped_lock lock{mutex_};
        const auto it = catalogs_.find(scale_key);
        return it != catalogs_.end() ? it->second : nullptr;
    }

    __attribute__((locks_excluded(mutex_))) auto store_catalog(std::uint32_t scale_key, std::shared_ptr<const CursorCatalog> catalog) noexcept -> std::shared_ptr<const CursorCatalog> {
        const std::scoped_lock lock{mutex_};
        auto [it, _] = catalogs_.try_emplace(scale_key, std::move(catalog));
        return it->second;
    }

    __attribute__((locks_excluded(mutex_))) auto store_cached(const CachedCursor& next) noexcept -> void {
        const std::scoped_lock lock{mutex_};
        cached_ = next;
    }

private:
    mutable std::mutex mutex_;
    CachedCursor cached_ __attribute__((guarded_by(mutex_))){};
    std::flat_map<std::uint32_t, std::shared_ptr<const CursorCatalog>> catalogs_ __attribute__((guarded_by(mutex_)));
};

constinit dispatch_once_t cursor_store_once = 0;
constinit CursorStore* _Nullable shared_cursor_store = nullptr;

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

auto cursor_store() noexcept -> CursorStore& {
    dispatch_once(&cursor_store_once, ^{
        shared_cursor_store = std::make_unique<CursorStore>().release();
    });
    return *shared_cursor_store;
}

auto read_cursor_bitmap(int connection, CursorKind kind, int identifier, std::vector<std::byte>& scratch) noexcept -> std::optional<CursorBitmap> {
    std::size_t length = 0U;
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
    if (sized != kCGErrorSuccess || length == 0U) {
        return std::nullopt;
    }
    scratch.resize(length);
    std::size_t row_bytes = 0U;
    std::size_t depth = 0U;
    std::size_t components = 0U;
    std::size_t bits = 0U;
    std::size_t frames = 0U;
    std::size_t duration = 0U;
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
    if (read != kCGErrorSuccess || length == 0U) {
        return std::nullopt;
    }
    Sha256Digest digest{};
    CC_SHA256(scratch.data(), static_cast<CC_LONG>(std::min(length, scratch.size())), digest.data());
    return CursorBitmap{.hot_spot = hot_spot, .size = bounds.size, .digest = digest};
}

auto build_cursor_catalog(int connection, std::vector<std::byte>& scratch) noexcept -> CursorCatalog {
    CursorCatalog catalog;
    std::flat_map<Sha256Digest, std::optional<std::string>> system_names;
    for (int id = 0;; ++id) {
        const char* _Nullable raw = SLSCursorNameForSystemCursor(id);
        if (raw == nullptr) {
            break;
        }
        const char* const nonnull_raw = raw;
        if (const auto bitmap = read_cursor_bitmap(connection, CursorKind::System, id, scratch)) {
            auto [it, inserted] = system_names.try_emplace(bitmap->digest, std::string{nonnull_raw});
            if (!inserted) {
                it->second = std::nullopt;
            }
        }
    }
    for (auto&& [digest, name] : system_names) {
        if (name) {
            catalog.emplace(digest, std::move(*name));
        }
    }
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
    CursorCatalog appkit_names;
    for (const CoreCursorEntry& entry : core_types) {
        if (const auto bitmap = read_cursor_bitmap(connection, CursorKind::Core, static_cast<int>(entry.type), scratch)) {
            appkit_names.try_emplace(bitmap->digest, entry.name);
        }
    }
    for (auto&& [digest, name] : appkit_names) {
        catalog.insert_or_assign(digest, std::move(name));
    }
    return catalog;
}

auto color_spaces_equal(CGColorSpaceRef _Nullable left, CGColorSpaceRef _Nullable right) noexcept -> bool {
    if (left == right) {
        return true;
    }
    return left != nullptr && right != nullptr && CFEqual(left, right) != 0U;
}

auto direct_rgba8_layout(CGImageRef image, bool allow_straight_alpha) noexcept -> std::optional<PixelLayout> {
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
    const bool alpha_last = alpha == kCGImageAlphaPremultipliedLast || alpha == kCGImageAlphaNoneSkipLast || (allow_straight_alpha && alpha == kCGImageAlphaLast);
    const bool alpha_first = alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaNoneSkipFirst || (allow_straight_alpha && alpha == kCGImageAlphaFirst);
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

auto load_u8x16(const std::uint8_t* ptr) noexcept -> simd_uchar16 {
    std::array<std::uint8_t, 16U> chunk{};
#pragma clang unsafe_buffer_usage begin
    std::ranges::copy(std::span<const std::uint8_t>{ptr, chunk.size()}, chunk.begin());
#pragma clang unsafe_buffer_usage end
    return std::bit_cast<simd_uchar16>(chunk);
}

auto rows_changed(const std::uint8_t* p0, const std::uint8_t* p1, const std::uint8_t* p2, std::size_t height, std::size_t row_length, std::size_t bytes_per_row, simd_uchar16 lane_mask) noexcept
    -> bool {
#pragma clang unsafe_buffer_usage begin
    for (std::size_t row = 0U; row < height; ++row) {
        const std::size_t base = row * bytes_per_row;
        const std::uint8_t* const r0 = p0 + base;
        const std::uint8_t* const r1 = p1 + base;
        const std::uint8_t* const r2 = p2 + base;
        std::size_t col = 0U;
        for (; col + 16U <= row_length; col += 16U) {
            const simd_uchar16 v0 = load_u8x16(r0 + col);
            const simd_uchar16 v1 = load_u8x16(r1 + col);
            const simd_uchar16 v2 = load_u8x16(r2 + col);
            const simd_uchar16 d01 = (v0 ^ v1) & lane_mask;
            const simd_uchar16 d12 = (v1 ^ v2) & lane_mask;
            if (simd_any((d01 == 0U) & (d12 != 0U))) {
                return true;
            }
        }
        for (; col < row_length; ++col) {
            const std::uint8_t mask = lane_mask[col & 15U];
            if (((r0[col] ^ r1[col]) & mask) == 0U && ((r1[col] ^ r2[col]) & mask) != 0U) {
                return true;
            }
        }
    }
#pragma clang unsafe_buffer_usage end
    return false;
}

auto scan_alpha_nonzero(const std::uint8_t* pixels, std::size_t width, std::size_t height, std::size_t row_bytes, std::uint8_t alpha_offset) noexcept -> bool {
    const std::size_t row_length = width * 4U;
    const simd_uchar16 alpha_mask = alpha_offset == 0U ? simd_uchar16{0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U}
                                                       : simd_uchar16{0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU, 0U, 0U, 0U, 0xFFU};
#pragma clang unsafe_buffer_usage begin
    for (std::size_t row = 0U; row < height; ++row) {
        const std::uint8_t* const line = pixels + (row * row_bytes);
        std::size_t col = 0U;
        for (; col + 16U <= row_length; col += 16U) {
            if (simd_any((load_u8x16(line + col) & alpha_mask) != 0U)) {
                return true;
            }
        }
        for (; col + 3U < row_length; col += 4U) {
            if (line[col + alpha_offset] != 0U) {
                return true;
            }
        }
    }
#pragma clang unsafe_buffer_usage end
    return false;
}

auto compute_region_contrasts(
    const std::uint8_t* pixels, std::size_t width, std::size_t height, std::size_t row_bytes, PixelLayout layout, std::span<const CGRect> regions, std::span<float> results) noexcept -> void {
    constexpr float luma_r = 0.2126F;
    constexpr float luma_g = 0.7152F;
    constexpr float luma_b = 0.0722F;
    const auto max_width = static_cast<double>(width);
    const auto max_height = static_cast<double>(height);
#pragma clang unsafe_buffer_usage begin
    for (std::size_t index = 0U; index < regions.size(); ++index) {
        const CGRect raw_rect = regions[index];
        if (CGRectIsNull(raw_rect) || CGRectIsEmpty(raw_rect) || !std::isfinite(raw_rect.origin.x) || !std::isfinite(raw_rect.origin.y) || !std::isfinite(raw_rect.size.width)
            || !std::isfinite(raw_rect.size.height)) {
            continue;
        }
        const CGRect rect = CGRectStandardize(raw_rect);
        const auto start_x = static_cast<std::size_t>(std::clamp(std::floor(CGRectGetMinX(rect)), 0.0, max_width));
        const auto start_y = static_cast<std::size_t>(std::clamp(std::floor(CGRectGetMinY(rect)), 0.0, max_height));
        const auto end_x = static_cast<std::size_t>(std::clamp(std::ceil(CGRectGetMaxX(rect)), 0.0, max_width));
        const auto end_y = static_cast<std::size_t>(std::clamp(std::ceil(CGRectGetMaxY(rect)), 0.0, max_height));
        if (start_x >= end_x || start_y >= end_y) {
            continue;
        }
        simd_float4 vmin = simd_make_float4(255.0F, 255.0F, 255.0F, 255.0F);
        simd_float4 vmax = simd_make_float4(0.0F, 0.0F, 0.0F, 0.0F);
        float min_luma = 255.0F;
        float max_luma = 0.0F;
        for (std::size_t row = start_y; row < end_y; ++row) {
            const std::uint8_t* const line = pixels + (row * row_bytes);
            std::size_t col = start_x;
            for (; col + 4U <= end_x; col += 4U) {
                const std::uint8_t* const px = line + (col * 4U);
                const simd_float4 r4 =
                    simd_make_float4(static_cast<float>(px[layout.r]), static_cast<float>(px[4U + layout.r]), static_cast<float>(px[8U + layout.r]), static_cast<float>(px[12U + layout.r]));
                const simd_float4 g4 =
                    simd_make_float4(static_cast<float>(px[layout.g]), static_cast<float>(px[4U + layout.g]), static_cast<float>(px[8U + layout.g]), static_cast<float>(px[12U + layout.g]));
                const simd_float4 b4 =
                    simd_make_float4(static_cast<float>(px[layout.b]), static_cast<float>(px[4U + layout.b]), static_cast<float>(px[8U + layout.b]), static_cast<float>(px[12U + layout.b]));
                const simd_float4 luma = (r4 * luma_r) + (g4 * luma_g) + (b4 * luma_b);
                vmin = simd_min(vmin, luma);
                vmax = simd_max(vmax, luma);
            }
            for (; col < end_x; ++col) {
                const std::uint8_t* const px = line + (col * 4U);
                const float luma = (luma_r * static_cast<float>(px[layout.r])) + (luma_g * static_cast<float>(px[layout.g])) + (luma_b * static_cast<float>(px[layout.b]));
                min_luma = std::min(min_luma, luma);
                max_luma = std::max(max_luma, luma);
            }
        }
        min_luma = std::min(min_luma, simd_reduce_min(vmin));
        max_luma = std::max(max_luma, simd_reduce_max(vmax));
        results[index] = (max_luma - min_luma) / 255.0F;
    }
#pragma clang unsafe_buffer_usage end
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" bool
ca_resolve_cursor(NSArray<NSNumber*>* windows, void(CF_NOESCAPE ^ on_system)(NSString* name), void(CF_NOESCAPE ^ on_custom)(NSString* digest_base64, CGPoint hot_spot, CGSize size)) noexcept {
    @autoreleasepool {
        const ca::CfRef<CGEventRef> event{CGEventCreate(nullptr)};
        if (!event) {
            return false;
        }
        CGPoint point = CGEventGetLocation(event.get());
        CGPoint local = CGPointZero;
        CGWindowID hit_window = kCGNullWindowID;
        int owner_conn = 0;
        if (SLSFindWindowAndOwner(SLSMainConnectionID(), 0, 1, 0, &point, &local, &hit_window, &owner_conn) != kCGErrorSuccess) {
            return false;
        }
        bool owns = false;
        for (NSNumber* number in windows) {
            if (number.unsignedIntValue == hit_window) {
                owns = true;
                break;
            }
        }
        if (!owns) {
            return false;
        }
        auto& store = cursor_store();
        const int seed = SLSCurrentCursorSeed();
        std::optional<CachedCursor> resolved = store.cached_for_seed(seed);
        if (!resolved) {
            const int connection = SLSMainConnectionID();
            std::vector<std::byte> scratch;
            const auto bitmap = read_cursor_bitmap(connection, CursorKind::Global, 0, scratch);
            if (!bitmap || SLSCurrentCursorSeed() != seed) {
                return false;
            }
            float scale = 0.0F;
            const std::uint32_t scale_key = SLSGetCursorScale(connection, &scale) == kCGErrorSuccess ? std::bit_cast<std::uint32_t>(scale) : 0xFFFFFFFFU;
            std::shared_ptr<const CursorCatalog> catalog = store.catalog_for(scale_key);
            if (!catalog) {
                catalog = store.store_catalog(scale_key, std::make_shared<CursorCatalog>(build_cursor_catalog(connection, scratch)));
            }
            CachedCursor next{
                .system_name = {},
                .hot_spot = bitmap->hot_spot,
                .size = bitmap->size,
                .digest = bitmap->digest,
                .seed = seed,
                .is_system = false,
                .valid = true,
            };
            if (const auto named = catalog->find(bitmap->digest); named != catalog->end()) {
                next.system_name = named->second;
                next.is_system = true;
            }
            store.store_cached(next);
            resolved = std::move(next);
        }
        if (resolved->is_system) {
            NSString* const _Nullable name = [[NSString alloc] initWithBytes:resolved->system_name.data() length:resolved->system_name.size() encoding:NSUTF8StringEncoding];
            on_system(name != nil ? name : @"");
        } else {
            NSData* const digest_data = [NSData dataWithBytes:resolved->digest.data() length:resolved->digest.size()];
            on_custom([digest_data base64EncodedStringWithOptions:0U], resolved->hot_spot, resolved->size);
        }
        return true;
    }
}

extern "C" bool ca_images_changed(CGImageRef first, CGImageRef second, CGImageRef after) noexcept {
    const std::size_t width = CGImageGetWidth(after);
    const std::size_t height = CGImageGetHeight(after);
    if (CGImageGetWidth(first) != width || CGImageGetHeight(first) != height || CGImageGetWidth(second) != width || CGImageGetHeight(second) != height) {
        return true;
    }
    if (width == 0U || height == 0U) {
        return false;
    }
    const std::size_t bpr = CGImageGetBytesPerRow(after);
    const std::size_t bpp = CGImageGetBitsPerPixel(after);
    const CGBitmapInfo info = CGImageGetBitmapInfo(after);
    const CGColorSpaceRef _Nullable space = CGImageGetColorSpace(after);
    constexpr simd_uchar16 all_lanes = {0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU, 0xFFU};
    if (bpp >= 8U && (bpp % 8U) == 0U && CGImageGetBytesPerRow(first) == bpr && CGImageGetBytesPerRow(second) == bpr && CGImageGetBitsPerPixel(first) == bpp && CGImageGetBitsPerPixel(second) == bpp
        && CGImageGetBitmapInfo(first) == info && CGImageGetBitmapInfo(second) == info && color_spaces_equal(CGImageGetColorSpace(first), space)
        && color_spaces_equal(CGImageGetColorSpace(second), space)) {
        const CGImageAlphaInfo alpha = CGImageGetAlphaInfo(after);
        const bool skip_alpha = alpha == kCGImageAlphaNoneSkipFirst || alpha == kCGImageAlphaNoneSkipLast;
        const auto layout = skip_alpha ? direct_rgba8_layout(after, false) : std::nullopt;
        if (!skip_alpha || layout) {
            const simd_uchar16 lane_mask = !layout ? all_lanes
                                                   : (layout->a == 0U ? simd_uchar16{0U, 0xFFU, 0xFFU, 0xFFU, 0U, 0xFFU, 0xFFU, 0xFFU, 0U, 0xFFU, 0xFFU, 0xFFU, 0U, 0xFFU, 0xFFU, 0xFFU}
                                                                      : simd_uchar16{0xFFU, 0xFFU, 0xFFU, 0U, 0xFFU, 0xFFU, 0xFFU, 0U, 0xFFU, 0xFFU, 0xFFU, 0U, 0xFFU, 0xFFU, 0xFFU, 0U});
            const std::size_t row_length = width * (bpp / 8U);
            if (bpr >= row_length) {
                const ca::CfRef<CFDataRef> d0{CGDataProviderCopyData(CGImageGetDataProvider(first))};
                const ca::CfRef<CFDataRef> d1{CGDataProviderCopyData(CGImageGetDataProvider(second))};
                const ca::CfRef<CFDataRef> d2{CGDataProviderCopyData(CGImageGetDataProvider(after))};
                const std::size_t needed = (height - 1U) * bpr + row_length;
                if (d0 && d1 && d2 && CFDataGetLength(d0.get()) >= 0 && CFDataGetLength(d1.get()) >= 0 && CFDataGetLength(d2.get()) >= 0
                    && static_cast<std::size_t>(CFDataGetLength(d0.get())) >= needed && static_cast<std::size_t>(CFDataGetLength(d1.get())) >= needed
                    && static_cast<std::size_t>(CFDataGetLength(d2.get())) >= needed) {
                    return rows_changed(CFDataGetBytePtr(d0.get()), CFDataGetBytePtr(d1.get()), CFDataGetBytePtr(d2.get()), height, row_length, bpr, lane_mask);
                }
            }
        }
    }
    VImageBuffer b0;
    VImageBuffer b1;
    VImageBuffer b2;
    const bool ok = b0.decode_rgba8(first) && b1.decode_rgba8(second) && b2.decode_rgba8(after);
    return ok && b0.raw().rowBytes == b2.raw().rowBytes && b1.raw().rowBytes == b2.raw().rowBytes ? rows_changed(static_cast<const std::uint8_t*>(b0.raw().data),
                                                                                                                 static_cast<const std::uint8_t*>(b1.raw().data),
                                                                                                                 static_cast<const std::uint8_t*>(b2.raw().data),
                                                                                                                 height,
                                                                                                                 width * 4U,
                                                                                                                 b2.raw().rowBytes,
                                                                                                                 all_lanes)
                                                                                                  : true;
}

extern "C" bool ca_image_has_alpha(CGImageRef image) noexcept {
    const std::size_t width = CGImageGetWidth(image);
    const std::size_t height = CGImageGetHeight(image);
    if (width == 0U || height == 0U) {
        return false;
    }
    const CGImageAlphaInfo alpha_info = CGImageGetAlphaInfo(image);
    if (alpha_info == kCGImageAlphaNone || alpha_info == kCGImageAlphaNoneSkipFirst || alpha_info == kCGImageAlphaNoneSkipLast) {
        return true;
    }
    if (const auto layout = direct_rgba8_layout(image, true)) {
        const std::size_t bpr = CGImageGetBytesPerRow(image);
        const std::size_t row_length = width * 4U;
        if (bpr >= row_length) {
            const ca::CfRef<CFDataRef> data{CGDataProviderCopyData(CGImageGetDataProvider(image))};
            const std::size_t needed = (height - 1U) * bpr + row_length;
            if (data && CFDataGetLength(data.get()) >= 0 && static_cast<std::size_t>(CFDataGetLength(data.get())) >= needed) {
                return scan_alpha_nonzero(CFDataGetBytePtr(data.get()), width, height, bpr, layout->a);
            }
        }
    }
    VImageBuffer decoded;
    if (!decoded.decode_rgba8(image) || decoded.raw().data == nullptr) {
        return false;
    }
    return scan_alpha_nonzero(static_cast<const std::uint8_t*>(decoded.raw().data), width, height, decoded.raw().rowBytes, 3U);
}

extern "C" void ca_image_region_contrasts(CGImageRef image, const CGRect* _Nullable rects, size_t count, float* _Nullable out_contrasts) noexcept {
    if (rects == nullptr || out_contrasts == nullptr || count == 0U) {
        return;
    }
#pragma clang unsafe_buffer_usage begin
    const std::span<const CGRect> regions{rects, count};
    const std::span<float> results{out_contrasts, count};
#pragma clang unsafe_buffer_usage end
    std::ranges::fill(results, 0.0F);
    const std::size_t width = CGImageGetWidth(image);
    const std::size_t height = CGImageGetHeight(image);
    if (width == 0U || height == 0U) {
        return;
    }
    if (const auto layout = direct_rgba8_layout(image, false)) {
        const std::size_t bpr = CGImageGetBytesPerRow(image);
        const std::size_t row_length = width * 4U;
        if (bpr >= row_length) {
            const ca::CfRef<CFDataRef> data{CGDataProviderCopyData(CGImageGetDataProvider(image))};
            const std::size_t needed = (height - 1U) * bpr + row_length;
            if (data && CFDataGetLength(data.get()) >= 0 && static_cast<std::size_t>(CFDataGetLength(data.get())) >= needed) {
                compute_region_contrasts(CFDataGetBytePtr(data.get()), width, height, bpr, *layout, regions, results);
                return;
            }
        }
    }
    VImageBuffer decoded;
    if (!decoded.decode_rgba8(image) || decoded.raw().data == nullptr) {
        return;
    }
    compute_region_contrasts(static_cast<const std::uint8_t*>(decoded.raw().data), width, height, decoded.raw().rowBytes, PixelLayout{.r = 0U, .g = 1U, .b = 2U, .a = 3U}, regions, results);
}

extern "C" CGDirectDisplayID ca_display_for_rect(CGRect rect) noexcept {
    CGDirectDisplayID display = kCGNullDirectDisplay;
    std::uint32_t count = 0U;
    return CGGetDisplaysWithRect(rect, 1U, &display, &count) == kCGErrorSuccess && count > 0U ? display : kCGNullDirectDisplay;
}

extern "C" CATypographicBounds ca_line_typographic_bounds(CTLineRef line) noexcept {
    CGFloat ascent = 0.0;
    CGFloat descent = 0.0;
    CGFloat leading = 0.0;
    const double advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    return CATypographicBounds{.advance = advance, .ascent = ascent, .descent = descent, .leading = leading};
}

extern "C" void ca_enumerate_attributed_runs(NSAttributedString* string, void(CF_NOESCAPE ^ visitor)(NSRange range, NSDictionary<NSAttributedStringKey, id>* attributes)) noexcept {
    @autoreleasepool {
        [string enumerateAttributesInRange:NSMakeRange(0U, string.length)
                                   options:0U
                                usingBlock:^(NSDictionary<NSAttributedStringKey, id>* const attributes, NSRange range, BOOL*) {
                                    visitor(range, attributes);
                                }];
    }
}
