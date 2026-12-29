#include <CommonCrypto/CommonDigest.h>
#include <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hxx"
#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"
#include "library.hxx"
#include "metal/compute.hxx"

using data::outcomes::each;
using test::material::made;
using test::metal::Compute_error;
using test::metal::Compute_failure;
using test::metal::ns_string;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texels = 2048U;
constexpr auto samples_at_once = 64U;
constexpr auto rows_at_once = 8U;
constexpr auto surrounding_side = 2048U;
constexpr auto degree = std::numbers::pi_v<float> / 180.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Named_shape {
    std::string name;
    material_surface surface;
    material_shape shape;
};

struct Shown_design {
    std::string name;
    NSDictionary* row;
    NSData* text;
    float side;
    std::shared_ptr<material_program> program;
};

struct Drawing {
    std::string shot;
    std::string light;
};

struct Stand {
    std::filesystem::path folder;
    std::filesystem::path output;
    std::uint32_t samples;
    NSData* stated;
    NSDictionary* scene;
    NSArray<NSArray<NSNumber*>*>* places;
    test::material::Library library;
    id<MTLDevice> device;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JSON]

auto loaded(const std::filesystem::path& file) -> std::expected<NSData*, Compute_error> {
    NSError* error = nil;
    NSData* const bytes = [NSData dataWithContentsOfFile:ns_string(file.native()) options:0 error:&error];
    return test::metal::present(bytes, Compute_failure::command, std::format("Cannot read {}", file.string()), error);
}

auto parsed(NSData* bytes) -> std::expected<NSDictionary*, Compute_error> {
    NSError* error = nil;
    NSDictionary* const document = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:&error];
    return test::metal::present(document, Compute_failure::command, "Cannot read JSON", error);
}

auto written(id document, const std::filesystem::path& file) -> std::expected<void, Compute_error> {
    NSError* error = nil;
    NSData* const bytes = [NSJSONSerialization dataWithJSONObject:document options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:&error];
    return test::metal::require(bytes != nil && [bytes writeToFile:ns_string(file.native()) options:0 error:&error], Compute_failure::command, std::format("Cannot write {}", file.string()), error);
}

auto number(NSDictionary* held, NSString* key, float absent = 0.0F) -> float {
    NSNumber* const value = held[key];
    return value != nil ? value.floatValue : absent;
}

auto triple(NSArray<NSNumber*>* held) -> simd_float3 { return {held[0].floatValue, held[1].floatValue, held[2].floatValue}; }

auto text(NSString* held) -> std::string {
    const char* const found = held.UTF8String;
    return found != nullptr ? std::string{found} : std::string{};
}

auto names(NSArray<NSString*>* _Nullable held) -> std::vector<std::string> {
    return std::views::indices(held.count) | std::views::transform([=](NSUInteger at) { return text(held[at]); }) | std::ranges::to<std::vector>();
}

auto digest(NSData* bytes) -> std::string {
    std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> held{};
    CC_SHA256(bytes.bytes, static_cast<CC_LONG>(bytes.length), held.data());
    return held | std::views::take(12) | std::views::transform([](unsigned char byte) static { return std::format("{:02x}", byte); }) | std::views::join | std::ranges::to<std::string>();
}

// --- [PICTURES]

auto space(CFStringRef name) -> std::unique_ptr<std::remove_pointer_t<CGColorSpaceRef>, std::constant_wrapper<CFRelease>> {
    return std::unique_ptr<std::remove_pointer_t<CGColorSpaceRef>, std::constant_wrapper<CFRelease>>{CGColorSpaceCreateWithName(name)};
}

auto pictured(const std::vector<simd_float4>& pixels, MTLSize size, bool linear, const std::filesystem::path& file) -> std::expected<void, Compute_error> {
    const auto coded = [](float value) static {
        const auto light = std::clamp(value, 0.0F, 1.0F);
        return static_cast<std::uint8_t>(std::lround(255.0F * (light <= 0.0031308F ? 12.92F * light : 1.055F * std::pow(light, 1.0F / 2.4F) - 0.055F)));
    };
    const auto shown = linear ? std::vector<std::uint8_t>{} : pixels | std::views::transform([&](simd_float4 pixel) {
        return std::array<std::uint8_t, 4>{coded(pixel.x), coded(pixel.y), coded(pixel.z), 255U};
    }) | std::views::join | std::ranges::to<std::vector>();
    const auto lane = linear ? sizeof(float) : sizeof(std::uint8_t);
    NSData* const bytes = linear ? [NSData dataWithBytes:pixels.data() length:pixels.size() * sizeof(simd_float4)] : [NSData dataWithBytes:shown.data() length:shown.size()];
    const CGBitmapInfo layout =
        static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast) | (linear ? static_cast<CGBitmapInfo>(kCGBitmapFloatComponents) | static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Host) : CGBitmapInfo{});
    const std::unique_ptr<std::remove_pointer_t<CGDataProviderRef>, std::constant_wrapper<CFRelease>> provider{CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes)};
    const auto colors = space(linear ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceSRGB);
    const std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>> image{CGImageCreate(
        size.width, size.height, 8U * lane, 32U * lane, 4U * lane * size.width, colors.get(), layout, provider.get(), nullptr, false, kCGRenderingIntentDefault)};
    const std::unique_ptr<std::remove_pointer_t<CGImageDestinationRef>, std::constant_wrapper<CFRelease>> destination{CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:ns_string(file.native())], linear ? CFSTR("com.ilm.openexr-image") : CFSTR("public.png"), 1U, nullptr)};
    const auto stored = [&] {
        CGImageDestinationAddImage(destination.get(), image.get(), nullptr);
        return CGImageDestinationFinalize(destination.get());
    };
    return test::metal::require(image && destination && stored(), Compute_failure::command, std::format("Cannot write {}", file.string()));
}

auto panorama(id<MTLDevice> device, const std::filesystem::path& file) -> std::expected<id<MTLTexture>, Compute_error> {
    const std::unique_ptr<std::remove_pointer_t<CGImageSourceRef>, std::constant_wrapper<CFRelease>> source{CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:ns_string(file.native())], nullptr)};
    const std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>> image {
        source ? CGImageSourceCreateImageAtIndex(source.get(), 0U, (__bridge CFDictionaryRef) @{(__bridge NSString*)kCGImageSourceShouldAllowFloat : @YES}) : nullptr
    };
    const auto filled = [&] -> std::expected<id<MTLTexture>, Compute_error> {
        const auto linear = space(kCGColorSpaceExtendedLinearSRGB);
        const auto width = CGImageGetWidth(image.get());
        const auto height = CGImageGetHeight(image.get());
        const std::unique_ptr<std::remove_pointer_t<CGImageRef>, std::constant_wrapper<CFRelease>> read{CGImageCreateCopyWithColorSpace(image.get(), linear.get())};
        std::vector<simd_float4> pixels(width * height);
        const CGBitmapInfo layout = static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast) | static_cast<CGBitmapInfo>(kCGBitmapFloatComponents) | static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Host);
        const std::unique_ptr<std::remove_pointer_t<CGContextRef>, std::constant_wrapper<CFRelease>> context{CGBitmapContextCreate(
            pixels.data(), width, height, 32U, width * sizeof(simd_float4), linear.get(), layout)};
        CGContextDrawImage(context.get(), CGRectMake(0.0, 0.0, double(width), double(height)), read ? read.get() : image.get());
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:width height:height mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead;
        const auto made = test::metal::present([device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate a panorama");
        return made.transform([&](id<MTLTexture> texture) {
            [texture replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:pixels.data() bytesPerRow:width * sizeof(simd_float4)];
            return texture;
        });
    };
    return image ? filled() : test::metal::failure(Compute_failure::command, std::format("Cannot read {}", file.string()));
}

// --- [LIBRARY]

auto compiled(const Stand& stand, const std::string& name, NSDictionary* row) -> std::expected<Shown_design, Compute_error> {
    return loaded(stand.folder / "designs" / (name + ".json")).and_then([&](NSData* bytes) {
        return made<material_design, material_design_destroy>(
            [&](auto into, auto error) { return material_design_read(&stand.library.handle(), static_cast<const char*>(bytes.bytes), bytes.length, into, error); })
            .and_then([](const std::shared_ptr<material_design>& design) static {
                return made<material_program, material_program_destroy>([&](auto into, auto error) { return material_design_compile(design.get(), nullptr, 0U, nullptr, into, error); });
            })
            .transform(
                [&](std::shared_ptr<material_program> program) { return Shown_design{.name = name, .row = row, .text = bytes, .side = number(row, @"side", 1.0F), .program = std::move(program)}; });
    });
}

// --- [STAND]

auto turned(float angle, simd_float3 axis) -> packed_quaternion {
    const auto turn = simd_quaternion(angle, axis).vector;
    return {turn.x, turn.y, turn.z, turn.w};
}

auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

auto matte(float albedo) -> material_texel {
    auto texel = material_texel_unformed();
    texel.surface.base = {albedo, albedo, albedo, 1.0F};
    texel.surface.specular.w = 0.0F;
    return texel;
}

auto neutral(NSDictionary* scene, NSString* name) -> material_texel {
    const id<NSObject> stated = static_cast<NSDictionary*>(scene[@"neutral"])[name];
    auto mirror = matte(0.0F);
    mirror.surface.conductor = {1.0F, 1.0F, 1.0F, 1.0F};
    mirror.surface.conductor_weight = 1.0F;
    mirror.surface.roughness = 0.0F;
    return [stated isKindOfClass:NSNumber.class] ? matte(static_cast<NSNumber*>(stated).floatValue) : mirror;
}

auto objects(NSDictionary* scene, const Shown_design& design) -> std::vector<Named_shape> {
    const auto side = design.side;
    const auto even = [&](NSString* name, material_form form, packed_float2 size, simd_float3 center, packed_quaternion turn) {
        return Named_shape{.name = text(name), .surface = {.texel = neutral(scene, name)}, .shape = {.form = form, .size = size, .center = stored(side * center), .turn = turn}};
    };
    const auto ball = [&](NSString* name) {
        NSDictionary* const held = scene[name];
        const auto around = 2.0F * std::numbers::pi_v<float> * number(held, @"radius") * side;
        return even(name, material_form_sphere, packed_float2{around, around}, triple(held[@"center"]), {});
    };
    NSDictionary* const block = scene[@"block"];
    NSDictionary* const floor = scene[@"floor"];
    NSDictionary* const card = scene[@"card"];
    const auto level = number(floor, @"z");
    const auto wide = number(card, @"bar_width");
    const auto high = number(card, @"height");
    const auto span = number(floor, @"side") * side;
    const auto bar = [&](int at) {
        return even(at % 2 == 0 ? @"card_black" : @"card_white",
            material_form_plane,
            packed_float2{wide * side, high * side},
            simd_float3{(static_cast<float>(at) + 0.5F) * wide - 0.5F * number(card, @"width"), number(card, @"y"), level + 0.5F * high},
            turned(90.0F * degree, simd_float3{1.0F, 0.0F, 0.0F}));
    };
    std::vector<Named_shape> held{
        Named_shape{
            .name = "block",
            .surface = {.program = design.program.get(), .extent = {side, side}, .texels = texels},
            .shape =
                {.form = material_form_cube,
                    .cells = 3U * texels / 2U,
                    .size = {3.0F * side, 2.0F * side},
                    .rounding = 2.0F * number(block, @"rounding"),
                    .center = stored(side * triple(block[@"center"])),
                    .turn = turned(degree * number(block, @"turn_about_z"), simd_float3{0.0F, 0.0F, 1.0F}),
                    .object = 1U}
        },
        even(@"floor", material_form_plane, packed_float2{span, span}, simd_float3{0.0F, 0.0F, level}, {}),
        ball(@"gray_ball"),
        ball(@"mirror_ball")
    };
    held.append_range(std::views::indices(static_cast<int>(std::lround(number(card, @"width") / wide))) | std::views::transform(bar));
    return held;
}

auto direction(float elevation, float azimuth) -> simd_float3 {
    const auto level = std::cos(degree * elevation);
    return {level * std::cos(degree * azimuth), level * std::sin(degree * azimuth), std::sin(degree * elevation)};
}

auto shot_of(NSDictionary* stated, float side) -> material_shot {
    const auto away = number(stated, @"distance");
    const bool above = number(stated, @"elevation") >= 90.0F;
    const auto turn = degree * number(stated, @"up_turned_about_z");
    const auto back = direction(number(stated, @"elevation"), number(stated, @"azimuth"));
    const auto right = above ? simd_float3{std::cos(turn), std::sin(turn), 0.0F} : simd_normalize(simd_cross(simd_float3{0.0F, 0.0F, 1.0F}, back));
    const auto up = simd_cross(back, right);
    const auto eye = side * (triple(stated[@"target"]) + away * back);
    NSNumber* const flat = stated[@"parallel"];
    const bool parallel = flat.boolValue;
    NSArray<NSNumber*>* const pixels = stated[@"pixels"];
    const auto across = number(stated, @"across") * (parallel ? side : 1.0F / away);
    const auto row = [](simd_float3 axis, float weight) static { return packed_float4{axis.x, axis.y, axis.z, weight}; };
    material_shot shot{.sampling = material_sampling_quick};
    shot.view.camera = {
        .view_to_world = {.rows = {row(right, 0.0F), row(up, 0.0F), row(back, 0.0F), row(eye, 1.0F)}},
        .lens = {.kind = parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear, .size = {across, across * pixels[1].floatValue / pixels[0].floatValue}}
    };
    shot.sampling.samples = samples_at_once;
    shot.sampling.bounces = 32U;
    shot.sampling.scatterings = 128U;
    shot.sampling.brightest = std::numeric_limits<float>::infinity();
    return shot;
}

auto lit(const Stand& stand, NSDictionary* light) -> std::expected<std::shared_ptr<material_lighting>, Compute_error> {
    NSDictionary* const lamp = light[@"distant_lamp"];
    const auto facing = number(lamp, @"irradiance_facing_it");
    const auto toward = stored(direction(number(lamp, @"elevation"), number(lamp, @"azimuth")));
    const auto distant = shading_light_facing(shading_light_shape_distant, toward, 0.5F * degree * number(lamp, @"width"), {.x = facing, .y = facing, .z = facing});
    return panorama(stand.device, stand.folder / "block" / text(light[@"panorama"])).and_then([&](id<MTLTexture> surroundings) {
        const material_light_sources rig{
            .lights = {.first = &distant, .count = lamp != nil ? 1U : 0U}, .panorama = surroundings, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .size = 1.0F, .side = surrounding_side
        };
        return made<material_lighting, material_lighting_destroy>([&](auto into, auto error) { return material_lighting_create(&stand.library.handle(), &rig, into, error); });
    });
}

// --- [DRAWING]

auto drawings(const Stand& stand, const Shown_design& design) -> std::vector<Drawing> {
    NSDictionary<NSString*, NSDictionary*>* const shots = stand.scene[@"shots"];
    NSDictionary* const once = stand.scene[@"once_a_host"];
    NSNumber* const transmits = design.row[@"transmits"];
    const auto applies = [&](const Drawing& drawing) {
        NSString* const only = static_cast<NSDictionary*>(static_cast<NSDictionary*>(stand.scene[@"lights"])[ns_string(drawing.light)])[@"only_where"];
        return only == nil || transmits.boolValue;
    };
    const auto lights = [&](const std::string& shot) {
        const bool added = text(once[@"design"]) == design.name && text(once[@"shot"]) == shot;
        return std::views::concat(names(shots[ns_string(shot)][@"lights"]), added ? names(once[@"lights"]) : std::vector<std::string>{}) | std::ranges::to<std::vector>();
    };
    return names([shots.allKeys sortedArrayUsingSelector:@selector(compare:)])
           | std::views::transform([&](const std::string& shot) {
                 return lights(shot) | std::views::transform([&](const std::string& light) { return Drawing{.shot = shot, .light = light}; }) | std::ranges::to<std::vector>();
             })
           | std::views::join
           | std::views::filter(applies)
           | std::ranges::to<std::vector>();
}

auto gathered(const Stand& stand, material_scene& scene, const material_lighting& lighting, const material_shot& shot, id<MTLTexture> radiance) -> std::expected<void, Compute_error> {
    const material_picture picture{.radiance = radiance};
    const auto passes = (stand.samples + samples_at_once - 1U) / samples_at_once;
    return each(std::views::indices(passes), [&](std::uint32_t pass) {
        auto next = shot;
        next.sampling.samples = std::min(samples_at_once, stand.samples - pass * samples_at_once);
        return test::material::accepted(test::material::answer([&](void** error) { return material_scene_render(&scene, &lighting, &next, 1U, &picture, scheduling_pace_shared, nullptr, error); }));
    });
}

auto draw(const Stand& stand, const Shown_design& design, const Drawing& drawing) -> std::expected<void, Compute_error> {
    @autoreleasepool {
        NSDictionary* const stated = static_cast<NSDictionary*>(stand.scene[@"shots"])[ns_string(drawing.shot)];
        NSDictionary* const light = static_cast<NSDictionary*>(stand.scene[@"lights"])[ns_string(drawing.light)];
        NSArray<NSNumber*>* const pixels = stated[@"pixels"];
        const auto size = MTLSizeMake(pixels[0].unsignedIntegerValue, pixels[1].unsignedIntegerValue, 1U);
        const auto without = names(light[@"without"]);
        const auto standing = objects(stand.scene, design) | std::views::filter([&](const Named_shape& held) { return !std::ranges::contains(without, held.name); }) | std::ranges::to<std::vector>();
        const auto shapes = standing | std::views::transform([](const Named_shape& held) static {
            auto shape = held.shape;
            shape.surfaces = &held.surface;
            shape.surface_count = 1U;
            return shape;
        }) | std::ranges::to<std::vector>();
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:size.width height:size.height mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        descriptor.storageMode = MTLStorageModeShared;
        const auto kept = [&](id<MTLTexture> radiance) {
            std::vector<simd_float4> values(size.width * size.height);
            [radiance getBytes:values.data() bytesPerRow:size.width * sizeof(simd_float4) fromRegion:MTLRegionMake2D(0U, 0U, size.width, size.height) mipmapLevel:0U];
            const auto stem = stand.output / design.name / std::format("{}-{}", drawing.shot, drawing.light);
            return pictured(values, size, true, stem.string() + ".exr").and_then([&] { return pictured(values, size, false, stem.string() + ".png"); });
        };
        return lit(stand, light).and_then([&](const std::shared_ptr<material_lighting>& lighting) {
            return made<material_scene, material_scene_destroy>([&](auto into, auto error) {
                return material_scene_create(&stand.library.handle(), shapes.data(), shapes.size(), nullptr, into, error);
            }).and_then([&](const std::shared_ptr<material_scene>& scene) {
                return test::metal::present([stand.device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate a picture").and_then([&](id<MTLTexture> radiance) {
                    return gathered(stand, *scene, *lighting, shot_of(stated, design.side), radiance).and_then([&] { return kept(radiance); });
                });
            });
        });
    }
}

// --- [PROPERTIES]

auto read_rows(const Stand& stand, const Shown_design& design) -> std::expected<void, Compute_error> {
    @autoreleasepool {
        const auto listed = stand.library.channels();
        const auto mask_of = [](const material_channel& held) static {
            const auto row = std::to_underlying(held.property) / test::material::Baked::row;
            return row < material_texel_rows ? std::uint64_t{1} << row : std::uint64_t{};
        };
        const auto is_stored = [&](const std::string& name) { return std::ranges::any_of(listed, [&](const material_channel& held) { return mask_of(held) != 0U && name == held.name; }); };
        NSMutableDictionary* const values = [NSMutableDictionary new];
        const auto valued = [&](const test::material::Baked& baked) {
            const auto at = [&](std::size_t property, NSArray<NSNumber*>* place) {
                const bool named = material_property_is_identity(static_cast<std::uint32_t>(property));
                const auto along = [&](NSUInteger axis) {
                    const auto position = place[axis].floatValue * static_cast<float>(texels) - (named ? 0.0F : 0.5F);
                    const auto first = std::floor(position);
                    return std::pair{static_cast<std::size_t>(first + static_cast<float>(texels)) % texels, named ? 0.0F : position - first};
                };
                const auto [x, across] = along(0U);
                const auto [y, down] = along(1U);
                const auto beside = [](std::size_t texel) static { return (texel + 1U) % texels; };
                const auto line = [&](std::size_t from) { return std::lerp(baked.at(property, x, from), baked.at(property, beside(x), from), across); };
                return std::lerp(line(y), line(beside(y)), down);
            };
            std::ranges::for_each(listed | std::views::filter([&](const material_channel& held) { return (mask_of(held) & baked.region.row_mask) != 0U; }), [&](const material_channel& found) {
                NSMutableArray* const rows = [NSMutableArray arrayWithCapacity:stand.places.count];
                std::ranges::for_each(std::views::indices(stand.places.count), [&](NSUInteger index) {
                    NSMutableArray* const lanes = [NSMutableArray arrayWithCapacity:found.lanes];
                    std::ranges::for_each(std::views::indices(found.lanes), [&](std::uint32_t lane) {
                        const auto value = at(std::to_underlying(found.property) + lane, stand.places[index]);
                        [lanes addObject:std::isfinite(value) ? static_cast<id>(@(value)) : NSNull.null];
                    });
                    [rows addObject:lanes];
                });
                values[ns_string(found.name)] = rows;
            });
        };
        const auto texel = design.side / static_cast<float>(texels);
        const auto read = [&](std::uint32_t first) {
            const auto mask = ((std::uint64_t{1} << std::min(rows_at_once, material_texel_rows - first)) - 1U) << first;
            return test::material::bake(*design.program, {.texel = texel, .width = texels, .height = texels, .overlap = 0.125F * design.side, .tiles = true, .row_mask = mask}).transform(valued);
        };
        return each(std::views::indices(static_cast<std::uint32_t>(material_texel_rows)) | std::views::stride(rows_at_once), read).and_then([&] {
            NSMutableArray* const absent = [NSMutableArray new];
            std::ranges::for_each(names(design.row[@"reads"]) | std::views::filter(std::not_fn(is_stored)), [&](const std::string& name) { [absent addObject:ns_string(name)]; });
            return written(
                @{
                    @"design" : ns_string(design.name),
                    @"producer" : @"material-stand",
                    @"read_from" : @"rows baked as the picture bakes them, filtered as it samples them",
                    @"points" : stand.places,
                    @"values" : values,
                    @"absent" : absent,
                    @"converted" : @{}
                },
                stand.output / design.name / "properties.json");
        });
    }
}

// --- [MANIFEST]

auto state_captures(const Stand& stand, const Shown_design& design, std::span<const Drawing> drawn) -> std::expected<void, Compute_error> {
    NSMutableArray* const captures = [NSMutableArray new];
    std::ranges::for_each(drawn, [&](const Drawing& drawing) {
        NSDictionary* const shot = static_cast<NSDictionary*>(stand.scene[@"shots"])[ns_string(drawing.shot)];
        NSDictionary* const light = static_cast<NSDictionary*>(stand.scene[@"lights"])[ns_string(drawing.light)];
        NSString* const view = shot[@"view"];
        NSString* const form = shot[@"form"];
        NSString* const rig = light[@"rig"];
        NSNumber* const elevation = shot[@"elevation"];
        [captures addObject:@{
            @"file" : ns_string(std::format("{}-{}.png", drawing.shot, drawing.light)),
            @"view" : view,
            @"form" : form,
            @"light" : ns_string(drawing.light),
            @"rig" : rig,
            @"setting" : ns_string(drawing.shot),
            @"width" : @(number(shot, @"across") * design.side),
            @"elevation" : elevation,
            @"distance" : @(number(shot, @"distance") * design.side)
        }];
    });
    const auto count = std::format("{}", stand.samples);
    return written(
        @{
            @"name" : ns_string(std::format("routes/{}/gpu", design.name)),
            @"medium" : @"material",
            @"provenance" : @{
                @"route" : @"gpu",
                @"producer" : @"material-stand",
                @"revision" : ns_string(std::format("interface {:016x}", materials_interface_digest)),
                @"specimen" : ns_string(std::format("{} on a block of {} m", design.name, design.side)),
                @"input" : ns_string(std::format("designs/{}.json {}", design.name, digest(design.text))),
                @"renderer" : ns_string(std::format("material_method_traced, {}", text(stand.device.name))),
                @"output_transform" : @"sRGB",
                @"settings" : @{
                    @"scene" : ns_string(digest(stand.stated)),
                    @"exposure" : @"1",
                    @"samples" : ns_string(count),
                    @"denoiser" : @"none",
                    @"tone_mapping" : @"none",
                    @"dither" : @"none",
                    @"texture_size" : ns_string(std::format("{} a face", texels)),
                    @"linear_files" : @"the same names with .exr",
                    @"properties" : @"properties.json"
                }
            },
            @"captures" : captures
        },
        stand.output / design.name / "manifest.json");
}

auto show(const Stand& stand, const std::string& name, NSDictionary* row) -> std::expected<void, Compute_error> {
    std::filesystem::create_directories(stand.output / name);
    return compiled(stand, name, row).and_then([&](const Shown_design& design) {
        const auto wanted = stand.samples > 0U ? drawings(stand, design) : std::vector<Drawing>{};
        const auto drawn = [&](const Drawing& drawing) { return draw(stand, design, drawing).transform([&] { std::println("{}/{}-{}", name, drawing.shot, drawing.light); }); };
        return read_rows(stand, design).and_then([&] { return each(wanted, drawn); }).and_then([&] {
            return wanted.empty() ? std::expected<void, Compute_error>{} : state_captures(stand, design, wanted);
        });
    });
}

auto show_all(std::span<const std::string> words) -> std::expected<void, Compute_error> {
    const std::filesystem::path folder{words[0]};
    const std::filesystem::path output{words[1]};
    const auto samples = [&] -> std::expected<std::uint32_t, Compute_error> {
        std::uint32_t count{};
        const auto& word = words[2];
        const auto read = std::from_chars(std::to_address(word.begin()), std::to_address(word.end()), count);
        return test::metal::require(read.ec == std::errc{} && read.ptr == std::to_address(word.end()), Compute_failure::command, "the samples are no whole number").transform([&] { return count; });
    };
    const auto chosen = words.subspan(3U);
    const auto places_of = [](NSDictionary* points) static {
        NSArray<NSDictionary*>* const entries = points[@"points"];
        NSMutableArray<NSArray<NSNumber*>*>* const places = [NSMutableArray arrayWithCapacity:entries.count];
        return each(std::views::indices(entries.count), [&](NSUInteger index) {
            NSArray<NSNumber*>* const place = entries[index][@"place"];
            return test::metal::present(place, Compute_failure::command, std::format("Point {} has no place", index)).transform([&](NSArray<NSNumber*>* coordinates) {
                [places addObject:coordinates];
            });
        }).transform([&] { return places; });
    };
    const auto shown = [&](const Stand& stand, NSDictionary* index) {
        const auto rows = chosen.empty() ? names([index.allKeys sortedArrayUsingSelector:@selector(compare:)]) : chosen | std::ranges::to<std::vector>();
        return each(rows, [&](const std::string& name) -> std::expected<void, Compute_error> {
            NSDictionary* const row = index[ns_string(name)];
            NSString* const scene = row[@"scene"];
            const bool stands = [scene isEqualToString:@"block"];
            return row == nil                   ? test::metal::failure(Compute_failure::command, std::format("{} is in no index", name))
                   : !stands && !chosen.empty() ? test::metal::failure(Compute_failure::command, std::format("{} stands in another scene than the block", name))
                   : !stands                    ? std::expected<void, Compute_error>{}
                                                : show(stand, name, row);
        });
    };
    return samples().and_then([&](std::uint32_t count) {
        return loaded(folder / "block" / "scene.json").and_then([&](NSData* stated) {
            return parsed(stated).and_then([&](NSDictionary* scene) {
                return loaded(folder / "designs" / "index.json").and_then(parsed).and_then([&](NSDictionary* index) {
                    return loaded(folder / "block" / "points.json").and_then(parsed).and_then(places_of).and_then([&](NSArray<NSArray<NSNumber*>*>* places) {
                        return test::material::Library::open().and_then([&](test::material::Library library) {
                            return test::metal::default_device().and_then([&](id<MTLDevice> device) {
                                return shown(
                                    {.folder = folder, .output = output, .samples = count, .stated = stated, .scene = scene, .places = places, .library = std::move(library), .device = device}, index);
                            });
                        });
                    });
                });
            });
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int count, char** const words) -> int {
    const auto run = [&] {
#pragma clang unsafe_buffer_usage begin
        const std::vector<std::string> given(words + 1, words + count);
#pragma clang unsafe_buffer_usage end
        return given.size() >= 3U ? show_all(given) : test::metal::failure(Compute_failure::command, "material-stand <routes folder> <output folder> <samples> [<design>...]\n");
    };
    const auto ended = test::metal::contain(run, "material stand").transform_error([](const Compute_error& error) static {
        test::metal::report(error.detail);
        return EXIT_FAILURE;
    });
    return ended ? EXIT_SUCCESS : ended.error();
}
