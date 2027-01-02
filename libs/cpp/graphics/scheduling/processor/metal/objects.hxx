#pragma once

#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/emulation/image.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/emulation/memory/bytes.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/textures.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCALARS]

extern "C" {

#pragma clang attribute push(__attribute__((external_source_symbol(language = "C", defined_in = "Foundation"))), apply_to = any(type_alias, record))

typedef std::size_t NSUInteger;

struct NSRange {
    NSUInteger location;
    NSUInteger length;
};

#pragma clang attribute pop
#pragma clang attribute push(__attribute__((external_source_symbol(language = "C", defined_in = "Metal"))), apply_to = any(type_alias, record, enum, enum_constant, variable))

struct MTLSize {
    NSUInteger width;
    NSUInteger height;
    NSUInteger depth;
};

struct MTLResourceID {
    std::uint64_t value;
};

// --- [ENUMERATIONS]

enum MTLPixelFormat : NSUInteger {
    MTLPixelFormatInvalid = scheduling_format_any,
    MTLPixelFormatR8Unorm = scheduling_format_r8_unorm,
    MTLPixelFormatR16Unorm = scheduling_format_r16_unorm,
    MTLPixelFormatR16Uint = scheduling_format_r16_uint,
    MTLPixelFormatR16Float = scheduling_format_r16_float,
    MTLPixelFormatR32Uint = scheduling_format_r32_uint,
    MTLPixelFormatR32Float = scheduling_format_r32_float,
    MTLPixelFormatRG16Float = scheduling_format_rg16_float,
    MTLPixelFormatRGBA8Unorm = scheduling_format_rgba8_unorm,
    MTLPixelFormatRG11B10Float = scheduling_format_rg11b10_float,
    MTLPixelFormatRG32Uint = scheduling_format_rg32_uint,
    MTLPixelFormatRG32Float = scheduling_format_rg32_float,
    MTLPixelFormatRGBA16Unorm = scheduling_format_rgba16_unorm,
    MTLPixelFormatRGBA16Float = scheduling_format_rgba16_float,
    MTLPixelFormatRGBA32Uint = scheduling_format_rgba32_uint,
    MTLPixelFormatRGBA32Float = scheduling_format_rgba32_float,
    MTLPixelFormatDepth32Float = scheduling_format_depth32_float
};

enum MTLDataType : NSUInteger {
    MTLDataTypeNone = 0,
    MTLDataTypeFloat = scheduling_constant_type_float,
    MTLDataTypeInt = scheduling_constant_type_int,
    MTLDataTypeUInt = scheduling_constant_type_uint,
    MTLDataTypeBool = scheduling_constant_type_bool
};

enum MTLTextureType : NSUInteger { MTLTextureType1D = 0, MTLTextureType2D = 2, MTLTextureType2DArray = 3, MTLTextureType3D = 7 };

enum MTLTextureSwizzle : std::uint8_t { MTLTextureSwizzleZero, MTLTextureSwizzleOne, MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha };

struct MTLTextureSwizzleChannels {
    MTLTextureSwizzle red;
    MTLTextureSwizzle green;
    MTLTextureSwizzle blue;
    MTLTextureSwizzle alpha;
};

typedef NSUInteger MTLTextureUsage;
typedef NSUInteger MTLResourceOptions;

// --- [OPTIONS]

inline constexpr MTLTextureUsage MTLTextureUsageUnknown = 0U;
inline constexpr MTLTextureUsage MTLTextureUsageShaderRead = 1U;
inline constexpr MTLTextureUsage MTLTextureUsageShaderWrite = 2U;
inline constexpr MTLTextureUsage MTLTextureUsageRenderTarget = 4U;
inline constexpr MTLTextureUsage MTLTextureUsageShaderAtomic = 32U;
inline constexpr MTLResourceOptions MTLResourceStorageModeShared = 0U;
inline constexpr MTLResourceOptions MTLResourceStorageModePrivate = 32U;
inline constexpr MTLTextureSwizzleChannels MTLTextureSwizzleChannelsDefault{
    .red = MTLTextureSwizzleRed, .green = MTLTextureSwizzleGreen, .blue = MTLTextureSwizzleBlue, .alpha = MTLTextureSwizzleAlpha
};

#pragma clang attribute pop
}

// --- [REFERENCES]

extern "C" [[clang::external_source_symbol(language = "Objective-C", defined_in = "ObjectiveC")]] inline constexpr std::nullptr_t nil = nullptr;

class MTLTexture;

auto registered(const shading_texture_memory& stated) -> std::shared_ptr<MTLTexture>;

#define OBJECT_PROPERTY(type, name) \
    auto read_##name() const -> type { return held_ != nullptr ? held_->name() : decltype(held_->name()){}; } \
    __declspec(property(get = read_##name)) type name

template <typename Object>
class [[clang::external_source_symbol(language = "Objective-C", defined_in = "ObjectiveC")]] _Nullable id {
public:
    constexpr id() = default;

    explicit(false) constexpr id(std::nullptr_t) {}

    explicit(false) id(std::shared_ptr<Object> made)
        : held_{std::move(made)} {}

    template <std::derived_from<Object> Kind>
        requires(!std::same_as<Kind, Object>)
    explicit(false) id(const id<Kind>& other)
        : held_{other.object()} {}

    explicit id(void* _Nullable stated)
        : held_{stated != nullptr ? std::make_shared<Object>() : nullptr} {}

    explicit id(void* _Nullable stated)
        requires std::same_as<Object, MTLTexture>
        : held_{stated != nullptr ? registered(*static_cast<const shading_texture_memory*>(stated)) : nullptr} {}

    template <std::derived_from<Object> Kind>
        requires(!std::same_as<Kind, Object>)
    explicit operator id<Kind>() const {
        return id<Kind>{std::static_pointer_cast<Kind>(held_)};
    }

    explicit operator void* _Nullable() const [[clang::lifetimebound]]
        requires std::same_as<Object, MTLTexture>
    {
        return held_ != nullptr ? &held_->memory() : nullptr;
    }

    auto object() const [[clang::lifetimebound]] -> const std::shared_ptr<Object>& { return held_; }

    auto operator==(const id&) const noexcept -> bool = default;

    friend auto operator==(const id& first, std::nullptr_t)->bool { return first.held_ == nullptr; }

    OBJECT_PROPERTY(NSUInteger, width);
    OBJECT_PROPERTY(NSUInteger, height);
    OBJECT_PROPERTY(NSUInteger, depth);
    OBJECT_PROPERTY(NSUInteger, arrayLength);
    OBJECT_PROPERTY(NSUInteger, mipmapLevelCount);
    OBJECT_PROPERTY(MTLPixelFormat, pixelFormat);
    OBJECT_PROPERTY(MTLTextureType, textureType);
    OBJECT_PROPERTY(MTLResourceID, gpuResourceID);
    OBJECT_PROPERTY(void*, contents);
    OBJECT_PROPERTY(NSUInteger, length);
    OBJECT_PROPERTY(std::uint64_t, gpuAddress);
    OBJECT_PROPERTY(std::uint64_t, maxBufferLength);
    OBJECT_PROPERTY(std::uint64_t, recommendedMaxWorkingSetSize);
    OBJECT_PROPERTY(std::uint64_t, currentAllocatedSize);
    OBJECT_PROPERTY(std::uint64_t, allocatedSize);

private:
    std::shared_ptr<Object> held_;
};

#undef OBJECT_PROPERTY

// --- [OBJECTS]

#pragma clang attribute push(__attribute__((external_source_symbol(language = "Objective-C", defined_in = "Foundation"))), apply_to = record)

class NSObject {
public:
    NSObject() = default;
    NSObject(NSObject&&) = delete;
    virtual ~NSObject();
};

class NSURL;

#pragma clang attribute pop

class [[clang::external_source_symbol(language = "Objective-C", defined_in = "Metal")]] MTLDevice final : public NSObject {
public:
    ~MTLDevice() override;

    static auto shared() -> id<MTLDevice>;

    static auto maxBufferLength() -> std::uint64_t { return PTRDIFF_MAX; }

    static auto recommendedMaxWorkingSetSize() -> std::uint64_t { return graphics::emulation::available_memory() + currentAllocatedSize(); }

    static auto currentAllocatedSize() -> std::uint64_t { return graphics::emulation::Bytes::held(); }
};

struct Occupied {
    const std::byte* _Nullable first{};
    std::size_t length{};
    std::size_t row{};
    std::size_t width{};

    auto overlaps(const Occupied& other) const -> bool;
};

#pragma clang attribute push(__attribute__((external_source_symbol(language = "Objective-C", defined_in = "Metal"))), apply_to = record)

class MTLAllocation : public NSObject {
public:
    virtual auto occupied() const -> Occupied;

    virtual auto allocatedSize() const -> std::uint64_t { return occupied().length; }
};

class MTLResource : public MTLAllocation {
public:
    ~MTLResource() override;
};

class MTLBuffer final : public MTLResource {
public:
    explicit MTLBuffer(std::size_t length)
        : bytes_{length} {}

    auto contents() const [[clang::lifetimebound]] -> void* { return bytes_.view().data(); }

    auto length() const -> NSUInteger { return bytes_.view().size(); }

    auto gpuAddress() const -> std::uint64_t { return std::bit_cast<std::uint64_t>(contents()); }

    auto occupied() const -> Occupied override;

private:
    graphics::emulation::Bytes bytes_;
};

class MTLTexture final : public MTLResource {
public:
    MTLTexture(const shading_texture_memory& stated,
        std::vector<graphics::emulation::Image_level> levels,
        std::shared_ptr<const void> kept = {},
        std::array<graphics::emulation::Image_lane, 4U> swizzle = graphics::emulation::Image{}.swizzle);

    auto width() const -> NSUInteger { return memory_.width; }

    auto height() const -> NSUInteger { return memory_.height; }

    auto depth() const -> NSUInteger { return memory_.depth > 0U ? memory_.depth : 1U; }

    auto arrayLength() const -> NSUInteger { return memory_.pictures > 0U ? memory_.pictures : 1U; }

    auto mipmapLevelCount() const -> NSUInteger { return levels_.size(); }

    auto pixelFormat() const -> MTLPixelFormat;

    auto textureType() const -> MTLTextureType { return memory_.depth > 0U ? MTLTextureType3D : memory_.pictures > 0U ? MTLTextureType2DArray : MTLTextureType2D; }

    auto gpuResourceID() -> MTLResourceID;

    auto allocatedSize() const -> std::uint64_t override;

    auto occupied() const -> Occupied override;

    auto memory(this auto& self [[clang::lifetimebound]]) -> auto& { return self.memory_; }

    auto image() const [[clang::lifetimebound]] -> const graphics::emulation::Image& { return image_; }

    auto view(std::size_t first, std::size_t count, std::optional<std::size_t> plane, const MTLTextureSwizzleChannels& channels) const -> std::shared_ptr<MTLTexture>;

private:
    shading_texture_memory memory_;
    std::vector<graphics::emulation::Image_level> levels_;
    std::shared_ptr<const void> kept_;
    graphics::emulation::Image image_;
    std::once_flag pictured_once_{};
    std::unique_ptr<const graphics::emulation::Raster> smaller_{};
    std::vector<graphics::emulation::Image_level> pictured_levels_{};
    graphics::emulation::Image pictured_{};
};

class MTLHeap final : public MTLAllocation {};

class MTLAccelerationStructure final : public MTLResource {};

class MTLComputePipelineState final : public NSObject {
public:
    ~MTLComputePipelineState() override;
};

class MTLLibrary final : public NSObject {
public:
    MTLLibrary()
        : kernels_{std::shared_ptr<void>{}, &graphics::emulation::emulation_kernels} {}

    explicit MTLLibrary(std::shared_ptr<const graphics::emulation::Kernel_list> kernels)
        : kernels_{std::move(kernels)} {}

    ~MTLLibrary() override;

    auto kernel(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const graphics::emulation::Kernel&> { return graphics::emulation::kernel_named(name, *kernels_); }

private:
    std::shared_ptr<const graphics::emulation::Kernel_list> kernels_;
};

class MTLFence final : public NSObject {};

class MTLCommandBuffer final : public NSObject {};

class MTLComputeCommandEncoder final : public NSObject {};

class MTL4CommandQueue final : public NSObject {
public:
    ~MTL4CommandQueue() override;
};

class MTL4CommandBuffer final : public NSObject {};

class MTL4ComputeCommandEncoder final : public NSObject {};

#pragma clang attribute pop

// --- [OPERATIONS] ----------------------------------------------------------------------

auto registered(std::shared_ptr<MTLTexture> made) -> std::shared_ptr<MTLTexture>;

#pragma clang assume_nonnull end
