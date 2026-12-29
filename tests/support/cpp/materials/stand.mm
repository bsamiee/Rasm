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
#include <map>
#include <memory>
#include <numbers>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"
#include "library.hxx"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"

using data::outcomes::each;
using test::material::accepted;
using test::material::answer;
using test::metal::Compute_error;
using test::metal::Compute_failure;
using test::metal::failure;
using test::metal::ns_string;
using test::metal::require;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texels = 2048U;
constexpr auto samples_at_once = 64U;
constexpr auto rows_at_once = 8U;
constexpr auto surrounding_side = 2048U;
constexpr auto degree = std::numbers::pi_v<float> / 180.0F;
constexpr CGBitmapInfo float_bitmap = static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast) | static_cast<CGBitmapInfo>(kCGBitmapFloatComponents) | static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Host);

// --- [TYPES] ---------------------------------------------------------------------------

struct Named_shape {
    material_surface surface;
    material_shape shape;
    NSString* name;
};

struct Shown_design {
    std::string name;
    std::string hash;
    NSDictionary* row;
    std::shared_ptr<material_program> program;
    float side;
};

struct Drawing {
    std::string shot;
    std::string light;
    NSDictionary* stated;
    NSDictionary* rig;
};

struct Stand {
    std::filesystem::path folder;
    std::filesystem::path output;
    std::string scene_digest;
    NSDictionary* scene;
    NSArray<NSArray<NSNumber*>*>* places;
    test::material::Library library;
    std::map<std::string, std::shared_ptr<material_lighting>, std::less<>> lightings{};
    std::uint32_t samples;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JSON]

template <typename Reference>
auto owned(Reference created) -> std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>> {
    return std::unique_ptr<std::remove_pointer_t<Reference>, std::constant_wrapper<CFRelease>>{created};
}

auto loaded(const std::filesystem::path& file) -> std::expected<NSData*, Compute_error> {
    NSError* error = nil;
    NSData* const bytes = [NSData dataWithContentsOfFile:ns_string(file.native()) options:0 error:&error];
    return test::metal::present(bytes, Compute_failure::command, std::format("Cannot read {}", file.string()), error);
}

auto parsed(NSData* bytes) -> std::expected<NSDictionary*, Compute_error> {
    NSError* error = nil;
    const id<NSObject> document = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:&error];
    NSDictionary* const object = [document isKindOfClass:NSDictionary.class] ? static_cast<NSDictionary*>(document) : nil;
    return test::metal::present(object, Compute_failure::command, "Cannot read JSON", error);
}

auto written(id document, const std::filesystem::path& file) -> std::expected<void, Compute_error> {
    NSError* error = nil;
    NSData* const bytes = [NSJSONSerialization dataWithJSONObject:document options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:&error];
    const bool saved = bytes != nil && [bytes writeToFile:ns_string(file.native()) options:0 error:&error];
    return require(saved, Compute_failure::command, std::format("Cannot write {}", file.string()), error);
}

auto ns_array(std::ranges::input_range auto&& items) -> NSArray* {
    const auto elements = std::forward<decltype(items)>(items) | std::ranges::to<std::vector<id>>();
    return [NSArray arrayWithObjects:elements.data() count:elements.size()];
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

auto names(NSArray<NSString*>* _Nullable held) {
    return std::views::indices(held.count) | std::views::transform([held](NSUInteger at) { return held[at]; });
}

auto keys(NSDictionary* held) { return names([held.allKeys sortedArrayUsingSelector:@selector(compare:)]); }

auto digest(NSData* bytes) -> std::string {
    std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> held{};
    constexpr std::size_t chunk = std::numeric_limits<CC_LONG>::max();
    const auto input = data::outcomes::borrowed(static_cast<const std::byte*>(bytes.bytes), bytes.length);
    CC_SHA256_CTX context{};
    CC_SHA256_Init(&context);
    std::ranges::for_each(std::views::indices(input.size()) | std::views::stride(chunk), [&](std::size_t first) {
        const auto part = input.subspan(first, std::min(chunk, input.size() - first));
        CC_SHA256_Update(&context, part.data(), static_cast<CC_LONG>(part.size()));
    });
    CC_SHA256_Final(held.data(), &context);
    return held | std::views::take(12) | std::views::transform([](unsigned char byte) static { return std::format("{:02x}", byte); }) | std::views::join | std::ranges::to<std::string>();
}

// --- [PICTURES]

auto rgba_texture(id<MTLDevice> device, MTLSize size, MTLTextureUsage usage, std::string_view detail) -> std::expected<id<MTLTexture>, Compute_error> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:size.width height:size.height mipmapped:NO];
    descriptor.usage = usage;
    descriptor.storageMode = MTLStorageModeShared;
    return test::metal::present([device newTextureWithDescriptor:descriptor], Compute_failure::texture, detail);
}

auto pictured(id<MTLTexture> radiance, const std::filesystem::path& stem) -> std::expected<void, Compute_error> {
    const auto width = radiance.width;
    const auto height = radiance.height;
    const auto count = width * height;
    const auto save = [&](NSData* bytes, std::string_view extension, CFStringRef kind, CFStringRef space, CGBitmapInfo layout) {
        const auto file = std::filesystem::path{stem}.concat(extension);
        const auto row = bytes.length / height;
        const auto bits = 8U * (row / width);
        const auto provider = owned(CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes));
        const auto colors = owned(CGColorSpaceCreateWithName(space));
        const auto image = owned(provider && colors ? CGImageCreate(width, height, bits / 4U, bits, row, colors.get(), layout, provider.get(), nullptr, false, kCGRenderingIntentDefault) : nullptr);
        const auto destination = owned(image ? CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:ns_string(file.native())], kind, 1U, nullptr) : nullptr);
        const auto finalized = [&] {
            CGImageDestinationAddImage(destination.get(), image.get(), nullptr);
            return CGImageDestinationFinalize(destination.get());
        };
        return require(destination && finalized(), Compute_failure::command, std::format("Cannot write {}", file.string()));
    };
    const auto coded = [](float value) static {
        const auto light = std::clamp(value, 0.0F, 1.0F);
        return static_cast<std::uint8_t>(std::lround(255.0F * (light <= 0.0031308F ? 12.92F * light : 1.055F * std::pow(light, 1.0F / 2.4F) - 0.055F)));
    };
    const auto allocated = [count](std::size_t stride) { return test::metal::present([NSMutableData dataWithLength:count * stride], Compute_failure::buffer, "Cannot allocate picture bytes"); };
    return allocated(sizeof(simd_float4)).and_then([&](NSMutableData* pixels) {
        [radiance getBytes:pixels.mutableBytes bytesPerRow:width * sizeof(simd_float4) fromRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U];
        return save(pixels, ".exr", CFSTR("com.ilm.openexr-image"), kCGColorSpaceExtendedLinearSRGB, float_bitmap)
            .and_then([&] { return allocated(sizeof(simd_uchar4)); })
            .and_then([&](NSMutableData* shown) {
                const auto linear = data::outcomes::borrowed(static_cast<const simd_float4*>(pixels.bytes), count);
                const auto encoded = data::outcomes::borrowed(static_cast<simd_uchar4*>(shown.mutableBytes), count);
                std::ranges::transform(linear, encoded.begin(), [&](simd_float4 pixel) { return simd_uchar4{coded(pixel.x), coded(pixel.y), coded(pixel.z), 255U}; });
                return save(shown, ".png", CFSTR("public.png"), kCGColorSpaceSRGB, static_cast<CGBitmapInfo>(kCGImageAlphaNoneSkipLast));
            });
    });
}

auto panorama(id<MTLDevice> device, const std::filesystem::path& file) -> std::expected<id<MTLTexture>, Compute_error> {
    const auto source = owned(CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:ns_string(file.native())], nullptr));
    const auto image = owned(source ? CGImageSourceCreateImageAtIndex(source.get(), 0U, (__bridge CFDictionaryRef) @{(__bridge NSString*)kCGImageSourceShouldAllowFloat : @YES}) : nullptr);
    const auto linear = owned(CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB));
    return require(image && linear, Compute_failure::command, std::format("Cannot read {}", file.string())).and_then([&] {
        const auto width = CGImageGetWidth(image.get());
        const auto height = CGImageGetHeight(image.get());
        const auto read = owned(CGImageCreateCopyWithColorSpace(image.get(), linear.get()));
        std::vector<simd_float4> pixels(width * height);
        const auto context = owned(CGBitmapContextCreate(pixels.data(), width, height, 32U, width * sizeof(simd_float4), linear.get(), float_bitmap));
        return require(context != nullptr, Compute_failure::command, std::format("Cannot decode {}", file.string())).and_then([&] {
            CGContextDrawImage(context.get(), CGRectMake(0.0, 0.0, static_cast<double>(width), static_cast<double>(height)), read ? read.get() : image.get());
            return rgba_texture(device, MTLSizeMake(width, height, 1U), MTLTextureUsageShaderRead, "Cannot allocate a panorama").transform([&](id<MTLTexture> texture) {
                test::metal::write_texels(texture, pixels);
                return texture;
            });
        });
    });
}

// --- [STAND]

auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

auto objects(NSDictionary* scene, const Shown_design& design) -> std::vector<Named_shape> {
    const auto side = design.side;
    const auto turned = [](float angle, simd_float3 axis) static -> packed_quaternion {
        const auto turn = simd_quaternion(angle, axis).vector;
        return {turn.x, turn.y, turn.z, turn.w};
    };
    const auto neutral = [neutrals = static_cast<NSDictionary*>(scene[@"neutral"])](NSString* name) {
        const id<NSObject> stated = neutrals[name];
        const bool diffuse = [stated isKindOfClass:NSNumber.class];
        const float albedo = diffuse ? static_cast<NSNumber*>(stated).floatValue : 0.0F;
        auto texel = material_texel_unformed();
        texel.surface.base = {albedo, albedo, albedo, 1.0F};
        texel.surface.specular.w = 0.0F;
        texel.surface.conductor.w = diffuse ? 0.0F : 1.0F;
        texel.surface.roughness = diffuse ? shading_surface_properties_dielectric.roughness : 0.0F;
        return texel;
    };
    const auto even = [&](NSString* name, material_form form, packed_float2 size, simd_float3 center, packed_quaternion turn = {}) {
        return Named_shape{.surface = {.texel = neutral(name)}, .shape = {.form = form, .size = {side * size.x, side * size.y}, .center = stored(side * center), .turn = turn}, .name = name};
    };
    const auto ball = [&](NSString* name) {
        NSDictionary* const entry = scene[name];
        const auto around = 2.0F * std::numbers::pi_v<float> * number(entry, @"radius");
        return even(name, material_form_sphere, packed_float2{around, around}, triple(entry[@"center"]));
    };
    NSDictionary* const block = scene[@"block"];
    NSDictionary* const floor = scene[@"floor"];
    NSDictionary* const card = scene[@"card"];
    const auto level = number(floor, @"z");
    const auto wide = number(card, @"bar_width");
    const auto high = number(card, @"height");
    const auto card_width = number(card, @"width");
    const auto card_y = number(card, @"y");
    const auto floor_side = number(floor, @"side");
    const auto card_turn = turned(90.0F * degree, simd_float3{1.0F, 0.0F, 0.0F});
    const auto bar = [&](long at) {
        return even(at % 2 == 0 ? @"card_black" : @"card_white",
            material_form_plane,
            packed_float2{wide, high},
            simd_float3{(static_cast<float>(at) + 0.5F) * wide - 0.5F * card_width, card_y, level + 0.5F * high},
            card_turn);
    };
    std::vector<Named_shape> held{
        {.surface = {.program = design.program.get(), .extent = {side, side}, .texels = texels},
            .shape =
                {.form = material_form_cube,
                    .cells = 3U * texels / 2U,
                    .size = {3.0F * side, 2.0F * side},
                    .rounding = 2.0F * number(block, @"rounding"),
                    .center = stored(side * triple(block[@"center"])),
                    .turn = turned(degree * number(block, @"turn_about_z"), simd_float3{0.0F, 0.0F, 1.0F}),
                    .object = 1U},
            .name = @"block"},
        even(@"floor", material_form_plane, packed_float2{floor_side, floor_side}, simd_float3{0.0F, 0.0F, level}),
        ball(@"gray_ball"),
        ball(@"mirror_ball")
    };
    held.append_range(std::views::indices(std::lround(card_width / wide)) | std::views::transform(bar));
    return held;
}

auto direction(float elevation, float azimuth) -> simd_float3 {
    const auto level = std::cos(degree * elevation);
    return {level * std::cos(degree * azimuth), level * std::sin(degree * azimuth), std::sin(degree * elevation)};
}

auto shot_of(NSDictionary* stated, float side) -> material_shot {
    const auto away = number(stated, @"distance");
    const auto elevation = number(stated, @"elevation");
    const auto turn = degree * number(stated, @"up_turned_about_z");
    const auto back = direction(elevation, number(stated, @"azimuth"));
    const auto eye = side * (triple(stated[@"target"]) + away * back);
    const auto right = elevation >= 90.0F ? simd_float3{std::cos(turn), std::sin(turn), 0.0F} : simd_normalize(simd_cross(simd_float3{0.0F, 0.0F, 1.0F}, back));
    const auto row = [](simd_float3 axis, float weight) static { return packed_float4{axis.x, axis.y, axis.z, weight}; };
    const bool parallel = static_cast<NSNumber*>(stated[@"parallel"]).boolValue;
    NSArray<NSNumber*>* const pixels = stated[@"pixels"];
    const auto across = number(stated, @"across") * (parallel ? side : 1.0F / away);
    material_shot shot{.sampling = material_sampling_quick};
    shot.view.camera = {
        .view_to_world = {.rows = {row(right, 0.0F), row(simd_cross(back, right), 0.0F), row(back, 0.0F), row(eye, 1.0F)}},
        .lens = {.kind = parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear, .size = {across, across * pixels[1].floatValue / pixels[0].floatValue}}
    };
    shot.sampling.bounces = 32U;
    shot.sampling.scatterings = 128U;
    shot.sampling.brightest = std::numeric_limits<float>::infinity();
    return shot;
}

auto lit(Stand& stand, const std::string& name, NSDictionary* light) -> std::expected<std::shared_ptr<material_lighting>, Compute_error> {
    return data::outcomes::present(data::outcomes::find(stand.lightings, name), [&] {
        NSDictionary* const lamp = light[@"distant_lamp"];
        const auto facing = number(lamp, @"irradiance_facing_it");
        const auto distant = shading_light_facing(
            shading_light_shape_distant, stored(direction(number(lamp, @"elevation"), number(lamp, @"azimuth"))), 0.5F * degree * number(lamp, @"width"), {.x = facing, .y = facing, .z = facing});
        const shading_light_rows lamps{.first = &distant, .count = lamp != nil ? 1U : 0U};
        return panorama(stand.library.device(), stand.folder / "block" / text(light[@"panorama"])).and_then([&](id<MTLTexture> surroundings) {
            return stand.library.lighting({.lights = lamps, .panorama = surroundings, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .size = 1.0F, .side = surrounding_side})
                .transform([&](std::shared_ptr<material_lighting> built) { return stand.lightings.try_emplace(name, std::move(built)).first->second; });
        });
    });
}

// --- [DRAWING]

auto drawings(const Stand& stand, const Shown_design& design) -> std::vector<Drawing> {
    NSDictionary<NSString*, NSDictionary*>* const shots = stand.scene[@"shots"];
    NSDictionary<NSString*, NSDictionary*>* const rigs = stand.scene[@"lights"];
    NSDictionary* const once = stand.scene[@"once_a_host"];
    NSNumber* const transmits = design.row[@"transmits"];
    NSString* const extra = text(once[@"design"]) == design.name ? once[@"shot"] : nil;
    return keys(shots)
           | std::views::transform([&](NSString* shot) {
                 NSDictionary* const stated = shots[shot];
                 return std::views::concat(names(stated[@"lights"]), names([extra isEqualToString:shot] ? once[@"lights"] : nil))
                        | std::views::filter([rigs, transmits](NSString* light) { return rigs[light][@"only_where"] == nil || transmits.boolValue; })
                        | std::views::transform([shot, stated, rigs](NSString* light) { return Drawing{.shot = text(shot), .light = text(light), .stated = stated, .rig = rigs[light]}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto draw_all(Stand& stand, const Shown_design& design, std::span<const Drawing> wanted) -> std::expected<void, Compute_error> {
    const auto all_shapes = objects(stand.scene, design);
    const auto starts = std::views::indices(stand.samples) | std::views::stride(samples_at_once);
    std::shared_ptr<material_scene> scene;
    return each(wanted, [&](const Drawing& drawing) {
        @autoreleasepool {
            NSArray<NSNumber*>* const pixels = drawing.stated[@"pixels"];
            const auto size = MTLSizeMake(pixels[0].unsignedIntegerValue, pixels[1].unsignedIntegerValue, 1U);
            NSArray<NSString*>* const without = drawing.rig[@"without"];
            const auto shapes = all_shapes | std::views::filter([without](const Named_shape& held) {
                return ![without containsObject:held.name];
            }) | std::views::transform([](const Named_shape& held) static {
                auto shape = held.shape;
                shape.surfaces = &held.surface;
                shape.surface_count = 1U;
                return shape;
            }) | std::ranges::to<std::vector>();
            return lit(stand, drawing.light, drawing.rig).and_then([&](const std::shared_ptr<material_lighting>& lighting) {
                const auto placed = scene ? accepted(answer(material_scene_edit, scene.get(), shapes.data(), shapes.size(), nullptr))
                                          : stand.library.scene(shapes).transform([&](std::shared_ptr<material_scene> made) { scene = std::move(made); });
                return placed.and_then([&] { return rgba_texture(stand.library.device(), size, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, "Cannot allocate a picture"); })
                    .and_then([&](id<MTLTexture> radiance) {
                        const auto shot = shot_of(drawing.stated, design.side);
                        const material_picture picture{.radiance = radiance};
                        const auto stem = std::format("{}-{}", drawing.shot, drawing.light);
                        return each(starts, [&](std::uint32_t first) {
                            auto next = shot;
                            next.sampling.samples = std::min(samples_at_once, stand.samples - first);
                            next.restarts = first == 0U ? 1U : 0U;
                            return accepted(answer(material_scene_render, scene.get(), lighting.get(), &next, 1UZ, &picture, scheduling_pace_shared, nullptr));
                        }).and_then([&] {
                              return pictured(radiance, stand.output / design.name / stem);
                          }).transform([&] { std::println("{}/{}", design.name, stem); });
                    });
            });
        }
    });
}

// --- [PROPERTIES]

auto read_rows(const Stand& stand, const Shown_design& design) -> std::expected<void, Compute_error> {
    @autoreleasepool {
        const auto listed = stand.library.channels();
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
                const auto beside = [](std::size_t cell) static { return (cell + 1U) % texels; };
                const auto line = [&](std::size_t from) { return std::lerp(baked.at(property, x, from), baked.at(property, beside(x), from), across); };
                return std::lerp(line(y), line(beside(y)), down);
            };
            const auto in_batch = [mask = baked.region.row_mask](const material_channel& held) {
                const auto row = material_row(held.property);
                return row < material_texel_rows && ((std::uint64_t{1} << row) & mask) != 0U;
            };
            std::ranges::for_each(listed | std::views::filter(in_batch), [&](const material_channel& found) {
                values[ns_string(found.name)] = ns_array(std::views::indices(stand.places.count) | std::views::transform([&](NSUInteger index) {
                    return ns_array(std::views::indices(found.lanes) | std::views::transform([&](std::uint32_t lane) {
                        const auto value = at(std::to_underlying(found.property) + lane, stand.places[index]);
                        return std::isfinite(value) ? static_cast<id>(@(value)) : NSNull.null;
                    }));
                }));
            });
        };
        const auto read = [&](std::uint32_t first) {
            const auto mask = ((std::uint64_t{1} << std::min(rows_at_once, material_texel_rows - first)) - 1U) << first;
            return stand.library.bake(*design.program, {.texel = design.side / static_cast<float>(texels), .width = texels, .overlap = 0.125F * design.side, .tiles = true, .row_mask = mask})
                .transform(valued);
        };
        return each(std::views::indices(static_cast<std::uint32_t>(material_texel_rows)) | std::views::stride(rows_at_once), read).and_then([&] {
            NSArray<NSString*>* const reads = design.row[@"reads"];
            return written(
                @{
                    @"design" : ns_string(design.name),
                    @"producer" : @"material-stand",
                    @"read_from" : @"rows baked as the picture bakes them, filtered as it samples them",
                    @"points" : stand.places,
                    @"values" : values,
                    @"absent" : ns_array(names(reads) | std::views::filter([values](NSString* name) { return values[name] == nil; })),
                    @"converted" : @{}
                },
                stand.output / design.name / "properties.json");
        });
    }
}

// --- [MANIFEST]

auto state_captures(const Stand& stand, const Shown_design& design, std::span<const Drawing> drawn) -> std::expected<void, Compute_error> {
    const auto capture = [&](const Drawing& drawing) {
        NSString* const view = drawing.stated[@"view"];
        NSString* const form = drawing.stated[@"form"];
        NSString* const rig = drawing.rig[@"rig"];
        NSNumber* const elevation = drawing.stated[@"elevation"];
        return @{
            @"file" : ns_string(std::format("{}-{}.png", drawing.shot, drawing.light)),
            @"view" : view,
            @"form" : form,
            @"light" : ns_string(drawing.light),
            @"rig" : rig,
            @"setting" : ns_string(drawing.shot),
            @"width" : @(number(drawing.stated, @"across") * design.side),
            @"elevation" : elevation,
            @"distance" : @(number(drawing.stated, @"distance") * design.side)
        };
    };
    return written(
        @{
            @"name" : ns_string(std::format("routes/{}/gpu", design.name)),
            @"medium" : @"material",
            @"provenance" : @{
                @"route" : @"gpu",
                @"producer" : @"material-stand",
                @"revision" : ns_string(std::format("interface {:016x}", materials_interface_digest)),
                @"specimen" : ns_string(std::format("{} on a block of {} m", design.name, design.side)),
                @"input" : ns_string(std::format("designs/{}.json {}", design.name, design.hash)),
                @"renderer" : ns_string(std::format("material_method_traced, {}", text(stand.library.device().name))),
                @"output_transform" : @"sRGB",
                @"settings" : @{
                    @"scene" : ns_string(stand.scene_digest),
                    @"exposure" : @"1",
                    @"samples" : ns_string(std::format("{}", stand.samples)),
                    @"denoiser" : @"none",
                    @"tone_mapping" : @"none",
                    @"dither" : @"none",
                    @"texture_size" : ns_string(std::format("{} a face", texels)),
                    @"linear_files" : @"the same names with .exr",
                    @"properties" : @"properties.json"
                }
            },
            @"captures" : ns_array(drawn | std::views::transform(capture))
        },
        stand.output / design.name / "manifest.json");
}

auto show(Stand& stand, const std::string& name, NSDictionary* row) -> std::expected<void, Compute_error> {
    std::filesystem::create_directories(stand.output / name);
    return loaded(stand.folder / "designs" / std::format("{}.json", name)).and_then([&](NSData* bytes) {
        const std::string_view source = bytes.length != 0U ? std::string_view{static_cast<const char*>(bytes.bytes), bytes.length} : std::string_view{};
        return stand.library.compile(source).and_then([&](std::shared_ptr<material_program> program) {
            const Shown_design design{.name = name, .hash = digest(bytes), .row = row, .program = std::move(program), .side = number(row, @"side", 1.0F)};
            const auto wanted = stand.samples > 0U ? drawings(stand, design) : std::vector<Drawing>{};
            return read_rows(stand, design).and_then([&] {
                return wanted.empty() ? std::expected<void, Compute_error>{} : draw_all(stand, design, wanted).and_then([&] { return state_captures(stand, design, wanted); });
            });
        });
    });
}

auto show_all(std::span<char* const> words) -> std::expected<void, Compute_error> {
    const std::filesystem::path folder{words[0]};
    const std::filesystem::path output{words[1]};
    std::uint32_t count{};
    const std::string_view samples{words[2]};
    const auto read = std::from_chars(std::to_address(samples.begin()), std::to_address(samples.end()), count);
    const auto chosen = words.subspan(3U);
    const auto places_of = [](NSDictionary* points) static {
        NSArray<NSDictionary*>* const entries = points[@"points"];
        return data::outcomes::traverse(std::views::indices(entries.count), [entries](NSUInteger index) {
            NSArray<NSNumber*>* const place = entries[index][@"place"];
            return test::metal::present(place, Compute_failure::command, std::format("Point {} has no place", index));
        }).transform([](const std::vector<NSArray<NSNumber*>*>& found) static -> NSArray<NSArray<NSNumber*>*>* { return [NSArray arrayWithObjects:found.data() count:found.size()]; });
    };
    const auto shown = [&](Stand& stand, NSDictionary* index) {
        const auto rows = chosen.empty() ? keys(index) | std::views::transform(text) | std::ranges::to<std::vector>() : chosen | std::ranges::to<std::vector<std::string>>();
        return each(rows, [&](const std::string& name) -> std::expected<void, Compute_error> {
            @autoreleasepool {
                NSDictionary* const row = index[ns_string(name)];
                NSString* const kind = row[@"scene"];
                return row == nil                        ? failure(Compute_failure::command, std::format("{} is in no index", name))
                       : [kind isEqualToString:@"block"] ? show(stand, name, row)
                                                         : require(chosen.empty(), Compute_failure::command, std::format("{} stands in another scene than the block", name));
            }
        });
    };
    return require(read.ec == std::errc{} && read.ptr == std::to_address(samples.end()), Compute_failure::command, "the samples are no whole number")
        .and_then([&] { return loaded(folder / "block" / "scene.json"); })
        .and_then([&](NSData* stated) {
            return parsed(stated).and_then([&](NSDictionary* scene) {
                return loaded(folder / "designs" / "index.json").and_then(parsed).and_then([&](NSDictionary* index) {
                    return loaded(folder / "block" / "points.json").and_then(parsed).and_then(places_of).and_then([&](NSArray<NSArray<NSNumber*>*>* places) {
                        return test::material::Library::open().and_then([&](test::material::Library library) {
                            Stand stand{.folder = folder, .output = output, .scene_digest = digest(stated), .scene = scene, .places = places, .library = std::move(library), .samples = count};
                            return shown(stand, index);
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
        const auto given = data::outcomes::borrowed(words, static_cast<std::size_t>(std::max(count, 0))) | std::views::drop(1);
        return given.size() >= 3U ? show_all(given) : failure(Compute_failure::command, "material-stand <routes folder> <output folder> <samples> [<design>...]\n");
    };
    const auto ended = test::metal::contain(run, "material stand").transform_error([](const Compute_error& error) static {
        test::metal::report(error.detail);
        return EXIT_FAILURE;
    });
    return ended ? EXIT_SUCCESS : ended.error();
}
