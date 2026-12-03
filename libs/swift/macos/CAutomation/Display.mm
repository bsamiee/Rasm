#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Sha256Digest = std::array<std::uint8_t, CC_SHA256_DIGEST_LENGTH>;

struct DigestHash {
    auto operator()(const Sha256Digest& digest) const noexcept -> std::size_t {
        std::size_t value = 0U;
        std::memcpy(&value, digest.data(), sizeof(value));
        return value;
    }
};

enum class CursorKind : std::uint8_t {
    Global,
    System,
    Core,
};

struct CursorBitmap {
    Sha256Digest digest;
    CGPoint hot_spot;
    CGSize size;
};

struct CachedCursor {
    std::string system_name;
    Sha256Digest digest;
    CGPoint hot_spot;
    CGSize size;
    int seed = 0;
    bool is_system = false;
    bool valid = false;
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

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto read_cursor_bitmap(int connection, CursorKind kind, int identifier, std::vector<std::byte>& scratch) -> std::optional<CursorBitmap> {
    std::size_t length = 0U;
    CGError sized = kCGErrorFailure;
    switch (kind) {
    case CursorKind::Global:
        sized = CGSGetGlobalCursorDataSize(connection, &length);
        break;
    case CursorKind::System:
        sized = CGSGetSystemDefinedCursorDataSize(connection, identifier, &length);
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
        read = CGSGetGlobalCursorData(connection, scratch.data(), &length, &row_bytes, &bounds, &hot_spot, &depth, &components, &bits);
        break;
    case CursorKind::System:
        read = CGSGetSystemDefinedCursorData(connection, identifier, scratch.data(), &length, &row_bytes, &bounds, &hot_spot, &depth, &components, &bits);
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
    return CursorBitmap{.digest = digest, .hot_spot = hot_spot, .size = bounds.size};
}

auto build_cursor_catalog(int connection, std::vector<std::byte>& scratch) -> std::unordered_map<Sha256Digest, std::string, DigestHash> {
    std::unordered_map<Sha256Digest, std::string, DigestHash> catalog;
    std::unordered_map<Sha256Digest, std::optional<std::string>, DigestHash> system_names;
    for (int id = 0;; ++id) {
        const char* _Nullable raw = CGSCursorNameForSystemCursor(id);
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
    for (auto& [digest, name] : system_names) {
        if (name) {
            catalog.emplace(digest, std::move(*name));
        }
    }
    std::vector<std::pair<NSInteger, std::string>> core_types;
    std::unordered_set<NSInteger> seen_types;
    const auto record_core = [&core_types, &seen_types](NSCursor* cursor, std::string name) {
        const NSInteger type = [cursor _coreCursorType];
        if (type != NSNotFound && seen_types.insert(type).second) {
            core_types.emplace_back(type, std::move(name));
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
    std::unordered_map<Sha256Digest, std::string, DigestHash> appkit_names;
    for (const auto& [type, name] : core_types) {
        if (const auto bitmap = read_cursor_bitmap(connection, CursorKind::Core, static_cast<int>(type), scratch)) {
            appkit_names.try_emplace(bitmap->digest, name);
        }
    }
    for (auto& [digest, name] : appkit_names) {
        catalog.insert_or_assign(digest, std::move(name));
    }
    return catalog;
}

auto rows_changed(const std::uint8_t* p0, const std::uint8_t* p1, const std::uint8_t* p2, std::size_t height, std::size_t row_length, std::size_t bytes_per_row) noexcept -> bool {
#pragma clang unsafe_buffer_usage begin
    for (std::size_t row = 0U; row < height; ++row) {
        const std::size_t base = row * bytes_per_row;
        const std::uint8_t* const r0 = p0 + base;
        const std::uint8_t* const r1 = p1 + base;
        const std::uint8_t* const r2 = p2 + base;
        std::size_t col = 0U;
#if defined(__aarch64__)
        for (; col + 16U <= row_length; col += 16U) {
            const uint8x16_t v0 = vld1q_u8(r0 + col);
            const uint8x16_t v1 = vld1q_u8(r1 + col);
            const uint8x16_t v2 = vld1q_u8(r2 + col);
            const uint8x16_t stable_and_changed = vbicq_u8(vceqq_u8(v0, v1), vceqq_u8(v1, v2));
            if (vmaxvq_u8(stable_and_changed) != 0U) {
                return true;
            }
        }
#endif
        for (; col < row_length; ++col) {
            if (r0[col] == r1[col] && r1[col] != r2[col]) {
                return true;
            }
        }
    }
#pragma clang unsafe_buffer_usage end
    return false;
}

auto decode_rgba8(CGImageRef image, vImage_Buffer& out_buffer) noexcept -> bool {
    vImage_CGImageFormat format{
        .bitsPerComponent = 8U,
        .bitsPerPixel = 32U,
        .colorSpace = nullptr,
        .bitmapInfo = static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedLast) | kCGBitmapByteOrder32Big,
        .version = 0U,
        .decode = nullptr,
        .renderingIntent = kCGRenderingIntentDefault,
    };
    return vImageBuffer_InitWithCGImage(&out_buffer, &format, nullptr, image, kvImageNoFlags) == kvImageNoError;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" bool ca_resolve_cursor(NSArray<NSNumber*>* windows,
                                  void (CF_NOESCAPE ^on_system)(NSString* name),
                                  void (CF_NOESCAPE ^on_custom)(NSString* digest_base64, CGPoint hot_spot, CGSize size)) noexcept {
    @autoreleasepool {
        const ca::CfRef<CGEventRef> event{CGEventCreate(nullptr)};
        if (!event) {
            return false;
        }
        CGPoint point = CGEventGetLocation(event.get());
        CGPoint local = CGPointZero;
        CGWindowID hit_window = kCGNullWindowID;
        int owner_conn = 0;
        if (SLSFindWindowAndOwner(CGSMainConnectionID(), 0, 1, 0, &point, &local, &hit_window, &owner_conn) != kCGErrorSuccess) {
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
        struct CursorStore {
            std::mutex mutex;
            CachedCursor cached{};
            std::unordered_map<std::uint32_t, std::unordered_map<Sha256Digest, std::string, DigestHash>> catalogs;
            std::vector<std::byte> scratch;
        };
        static CursorStore& store = *new CursorStore();
        try {
            const std::scoped_lock lock{store.mutex};
            const int seed = CGSCurrentCursorSeed();
            if (!store.cached.valid || store.cached.seed != seed) {
                const int connection = CGSMainConnectionID();
                const auto bitmap = read_cursor_bitmap(connection, CursorKind::Global, 0, store.scratch);
                if (!bitmap || CGSCurrentCursorSeed() != seed) {
                    return false;
                }
                float scale = 0.0F;
                const std::uint32_t scale_key = CGSGetCursorScale(connection, &scale) == kCGErrorSuccess ? std::bit_cast<std::uint32_t>(scale) : 0xFFFFFFFFU;
                auto [it, inserted] = store.catalogs.try_emplace(scale_key);
                if (inserted) {
                    it->second = build_cursor_catalog(connection, store.scratch);
                }
                store.cached = CachedCursor{
                    .system_name = {},
                    .digest = bitmap->digest,
                    .hot_spot = bitmap->hot_spot,
                    .size = bitmap->size,
                    .seed = seed,
                    .is_system = false,
                    .valid = true,
                };
                if (const auto named = it->second.find(bitmap->digest); named != it->second.end()) {
                    store.cached.system_name = named->second;
                    store.cached.is_system = true;
                }
            }
            if (store.cached.is_system) {
                NSString* const _Nullable name = [[NSString alloc] initWithBytes:store.cached.system_name.data() length:store.cached.system_name.size() encoding:NSUTF8StringEncoding];
                on_system(name != nil ? name : @"");
            } else {
                NSData* const digest_data = [NSData dataWithBytes:store.cached.digest.data() length:store.cached.digest.size()];
                on_custom([digest_data base64EncodedStringWithOptions:0U], store.cached.hot_spot, store.cached.size);
            }
            return true;
        } catch (...) {
            return false;
        }
    }
}

extern "C" bool ca_images_changed(CGImageRef first, CGImageRef second, CGImageRef after) noexcept {
    const std::size_t width = CGImageGetWidth(after);
    const std::size_t height = CGImageGetHeight(after);
    if (CGImageGetWidth(first) != width || CGImageGetHeight(first) != height || CGImageGetWidth(second) != width || CGImageGetHeight(second) != height) {
        return true;
    }
    const std::size_t bpr = CGImageGetBytesPerRow(after);
    const std::size_t bpp = CGImageGetBitsPerPixel(after);
    const CGBitmapInfo info = CGImageGetBitmapInfo(after);
    if (bpp >= 8U && (bpp % 8U) == 0U && CGImageGetBytesPerRow(first) == bpr && CGImageGetBytesPerRow(second) == bpr && CGImageGetBitsPerPixel(first) == bpp
        && CGImageGetBitsPerPixel(second) == bpp && CGImageGetBitmapInfo(first) == info && CGImageGetBitmapInfo(second) == info) {
        const ca::CfRef<CFDataRef> d0{CGDataProviderCopyData(CGImageGetDataProvider(first))};
        const ca::CfRef<CFDataRef> d1{CGDataProviderCopyData(CGImageGetDataProvider(second))};
        const ca::CfRef<CFDataRef> d2{CGDataProviderCopyData(CGImageGetDataProvider(after))};
        const std::size_t row_length = width * (bpp / 8U);
        const std::size_t needed = height > 0U ? (height - 1U) * bpr + row_length : 0U;
        if (d0 && d1 && d2 && static_cast<std::size_t>(CFDataGetLength(d0.get())) >= needed && static_cast<std::size_t>(CFDataGetLength(d1.get())) >= needed
            && static_cast<std::size_t>(CFDataGetLength(d2.get())) >= needed) {
            return rows_changed(CFDataGetBytePtr(d0.get()), CFDataGetBytePtr(d1.get()), CFDataGetBytePtr(d2.get()), height, row_length, bpr);
        }
    }
    vImage_Buffer b0{};
    vImage_Buffer b1{};
    vImage_Buffer b2{};
    const bool ok = decode_rgba8(first, b0) && decode_rgba8(second, b1) && decode_rgba8(after, b2);
    const bool changed = ok && b0.rowBytes == b2.rowBytes && b1.rowBytes == b2.rowBytes
        ? rows_changed(static_cast<const std::uint8_t*>(b0.data), static_cast<const std::uint8_t*>(b1.data), static_cast<const std::uint8_t*>(b2.data), height, width * 4U, b2.rowBytes)
        : true;
    std::free(b0.data);
    std::free(b1.data);
    std::free(b2.data);
    return changed;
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

extern "C" void ca_enumerate_attributed_runs(NSAttributedString* string, void (CF_NOESCAPE ^visitor)(NSRange range, NSDictionary<NSAttributedStringKey, id>* attributes)) noexcept {
    @autoreleasepool {
        [string enumerateAttributesInRange:NSMakeRange(0U, string.length)
                                   options:0U
                                usingBlock:^(NSDictionary<NSAttributedStringKey, id>* const attributes, NSRange range, BOOL*) {
                                    visitor(range, attributes);
                                }];
    }
}
