#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#include <array>
#include <cstdint>
#include <string_view>

#include "CAutomation.h"

// --- [MODELS] --------------------------------------------------------------------------

@interface CAStandardCursor ()
- (instancetype)initWithName:(NSString*)name cursor:(NSCursor*)cursor NS_DESIGNATED_INITIALIZER;
@end

@implementation CAStandardCursor

- (instancetype)initWithName:(NSString*)name cursor:(NSCursor*)cursor {
    self = [super init];
    if (self != nil) {
        _name = [name copy];
        _cursor = cursor;
    }
    return self;
}

@end

@interface CAAttributedRun ()
- (instancetype)initWithRange:(NSRange)range attributes:(NSDictionary<NSAttributedStringKey, id>*)attributes NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAttributedRun

- (instancetype)initWithRange:(NSRange)range attributes:(NSDictionary<NSAttributedStringKey, id>*)attributes {
    self = [super init];
    if (self != nil) {
        _range = range;
        _attributes = [attributes copy];
    }
    return self;
}

@end

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct NamedCursorEntry {
    std::string_view name;
    NSCursor* (*make)();
};

struct HorizontalCursorEntry {
    std::string_view name;
    NSHorizontalDirections directions;
};

struct VerticalCursorEntry {
    std::string_view name;
    NSVerticalDirections directions;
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

constexpr auto column_cursors = std::to_array<HorizontalCursorEntry>({
    HorizontalCursorEntry{.name = "columnResizeCursor left", .directions = NSHorizontalDirectionsLeft},
    HorizontalCursorEntry{.name = "columnResizeCursor right", .directions = NSHorizontalDirectionsRight},
});

constexpr auto row_cursors = std::to_array<VerticalCursorEntry>({
    VerticalCursorEntry{.name = "rowResizeCursor up", .directions = NSVerticalDirectionsUp},
    VerticalCursorEntry{.name = "rowResizeCursor down", .directions = NSVerticalDirectionsDown},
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

auto ns_string_of(std::string_view text) noexcept -> NSString* {
    NSString* const _Nullable created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created != nil ? created : @"";
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" NSArray<CAStandardCursor*>* ca_standard_cursors(void) noexcept {
    @autoreleasepool {
        constexpr NSUInteger capacity = named_cursors.size() + column_cursors.size() + row_cursors.size() + (frame_positions.size() * frame_directions.size());
        NSMutableArray<CAStandardCursor*>* const cursors = [NSMutableArray arrayWithCapacity:capacity];
        for (const NamedCursorEntry entry : named_cursors) {
            [cursors addObject:[[CAStandardCursor alloc] initWithName:ns_string_of(entry.name) cursor:entry.make()]];
        }
        for (const HorizontalCursorEntry entry : column_cursors) {
            [cursors addObject:[[CAStandardCursor alloc] initWithName:ns_string_of(entry.name) cursor:[NSCursor columnResizeCursorInDirections:entry.directions]]];
        }
        for (const VerticalCursorEntry entry : row_cursors) {
            [cursors addObject:[[CAStandardCursor alloc] initWithName:ns_string_of(entry.name) cursor:[NSCursor rowResizeCursorInDirections:entry.directions]]];
        }
        for (const FramePositionEntry edge : frame_positions) {
            for (const FrameDirectionEntry direction : frame_directions) {
                NSString* const label = [NSString stringWithFormat:@"frameResizeCursor %@ %@", ns_string_of(edge.edge), ns_string_of(direction.label)];
                NSCursor* const cursor = [NSCursor frameResizeCursorFromPosition:edge.position inDirections:direction.directions];
                [cursors addObject:[[CAStandardCursor alloc] initWithName:label cursor:cursor]];
            }
        }
        return [cursors copy];
    }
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

extern "C" NSArray<CAAttributedRun*>* ca_attributed_runs(NSAttributedString* string) noexcept {
    @autoreleasepool {
        NSMutableArray<CAAttributedRun*>* const runs = [[NSMutableArray alloc] init];
        [string enumerateAttributesInRange:NSMakeRange(0U, string.length)
                                   options:0U
                                usingBlock:^(NSDictionary<NSAttributedStringKey, id>* const attributes, NSRange range, BOOL*) {
                                    [runs addObject:[[CAAttributedRun alloc] initWithRange:range attributes:attributes]];
                                }];
        return [runs copy];
    }
}
