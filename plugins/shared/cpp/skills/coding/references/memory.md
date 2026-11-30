# [MEMORY]

## [01]-[OWNERSHIP]

Lease length selects storage, and no view outlives the owner it reads:

| [INDEX] | [LEASE]                                    | [TYPE]                                                                     |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------------- |
|  [01]   | One call                                   | `std::span<const T>` input, `std::span<T>` destination, `std::mdspan` grid |
|  [02]   | Scratch of one call, bound at compile time | `std::array<T, N>` local                                                   |
|  [03]   | Scratch of one call, sized by its data     | `std::pmr::vector<T>` over the caller's memory resource                    |
|  [04]   | Scratch reused across calls                | `std::vector<T>` member cleared per call, capacity kept                    |
|  [05]   | Scratch of a parallel pass                 | One `std::vector<T>` under a `std::mdspan`, a row per band                 |
|  [06]   | Storage a receiver keeps                   | `std::vector<T>` by value, moved into place                                |
|  [07]   | Text a C call or formatter fills           | `std::string` grown through `resize_and_overwrite`                         |
|  [08]   | Storage a host or the OS allocates         | Move-only owner releasing it once, views from its accessors                |

- Owners outlive every view and every worker reading one, so a `std::jthread` crew is declared after the storage it borrows
- `std::span<const T>` refuses writes through itself alone, and another view of the same storage still writes it

## [02]-[LAYOUT]

Fields sit in descending alignment:

```cpp
#include <cstdint>

struct Loose {
    bool selected;
    std::uint64_t object;
    std::uint16_t material;
    float depth;
};

struct Dense {
    std::uint64_t object;
    float depth;
    std::uint16_t material;
    bool selected;
};

static_assert(sizeof(Loose) == 24 && sizeof(Dense) == 16);
```

Both hold one sample of a render's object, depth, and material channels. `clang++ -c -o /dev/null -Xclang -fdump-record-layouts-simple <file>` prints size, alignment, and field offsets of each record a unit uses, and `-Wpadded` names each padded field.

## [03]-[COLUMNS]

Fields a pass reads without their neighbors are one array each, behind a type that keeps their lengths equal:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <span>
#include <vector>

class Mesh {
public:
    auto add(std::array<float, 3> vertex, std::array<float, 3> normal, std::uint32_t color) -> void {
        vertices_.push_back(vertex);
        normals_.push_back(normal);
        colors_.push_back(color);
    }

    [[nodiscard]] auto vertices() const noexcept [[clang::lifetimebound]] -> std::span<const std::array<float, 3>> { return vertices_; }

private:
    std::vector<std::array<float, 3>> vertices_;
    std::vector<std::array<float, 3>> normals_;
    std::vector<std::uint32_t> colors_;
};

[[nodiscard]] inline auto floor_of(const Mesh& mesh) -> std::optional<float> {
    const auto vertices = mesh.vertices();
    const auto lowest = std::ranges::min_element(vertices, {}, [](const std::array<float, 3>& vertex) { return vertex[2]; });
    return lowest == vertices.end() ? std::nullopt : std::optional{(*lowest)[2]};
}
```

openNURBS keeps mesh vertices, normals, and colors as separate arrays (`m_V`, `m_N`, `m_C`), and `floor_of` loads vertices alone, leaving normals and colors out of the cache.

## [04]-[HANDLES]

References into a pool that reuses its slots are an index with a generation:

```cpp
#include <cstdint>
#include <limits>
#include <optional>
#include <utility>
#include <vector>

struct Slot {
    std::uint32_t index;
    std::uint32_t generation;

    friend constexpr auto operator==(Slot, Slot) noexcept -> bool = default;
};

template <typename Value>
class Pool {
public:
    [[nodiscard]] constexpr auto add(Value value) -> std::optional<Slot> {
        if (!free_.empty()) {
            const auto index = free_.back();
            free_.pop_back();
            values_[index].emplace(std::move(value));
            return Slot{.index = index, .generation = generations_[index]};
        }
        if (!std::in_range<std::uint32_t>(values_.size())) {
            return std::nullopt;
        }
        const auto index = static_cast<std::uint32_t>(values_.size());
        values_.emplace_back(std::move(value));
        generations_.push_back(0);
        return Slot{.index = index, .generation = 0};
    }

    [[nodiscard]] constexpr auto find(Slot slot) noexcept [[clang::lifetimebound]] -> std::optional<Value&> {
        return slot.index < values_.size() && generations_[slot.index] == slot.generation ? std::optional<Value&>{*values_[slot.index]} : std::nullopt;
    }

    constexpr auto remove(Slot slot) -> void {
        if (!find(slot)) {
            return;
        }
        values_[slot.index].reset();
        generations_[slot.index] += 1;
        if (generations_[slot.index] != std::numeric_limits<std::uint32_t>::max()) {
            free_.push_back(slot.index);
        }
    }

private:
    std::vector<std::optional<Value>> values_;
    std::vector<std::uint32_t> generations_;
    std::vector<std::uint32_t> free_;
};
```

Slots survive growth of `values_`, and a slot removed and reused answers `std::nullopt` to its old holder. Removal destroys the value at once, and a slot whose generation reaches its maximum retires, so no generation a stale holder keeps comes back.

## [05]-[SCRATCH]

Text for a hot path is formatted into storage its caller owns, and a text longer than that storage is an absence:

```cpp
#include <cstdint>
#include <format>
#include <iterator>
#include <optional>
#include <span>
#include <string_view>

[[nodiscard]] inline auto label_of(std::span<char> buffer, std::uint32_t pass, std::uint32_t tile) -> std::optional<std::string_view> {
    const auto written = std::format_to_n(buffer.begin(), std::ssize(buffer), "pass {} tile {}", pass, tile);
    return written.size > std::ssize(buffer) ? std::nullopt : std::optional{std::string_view{buffer.begin(), written.out}};
}
```

Metal debug labels name each pass and tile of a frame with no heap string per encoder.

- Kernels write their destination directly, and one copy precedes a stage that overwrites an input a later step reads
- `std::vector` value-initializes each element it adds, so scratch a kernel writes whole reuses a member's capacity across calls

## [06]-[VIEWS]

Views reshape storage in place of copying it, and a strided mapping selects one channel of interleaved texels:

```cpp
#include <array>
#include <cstddef>
#include <mdspan>
#include <optional>
#include <span>

using Plane = std::mdspan<float, std::dims<2>, std::layout_stride>;

[[nodiscard]] inline auto plane_of(std::span<float> rgba, std::dims<2> extents, std::size_t pitch, std::size_t channel) -> std::optional<Plane> {
    const std::layout_stride::mapping<std::dims<2>> mapping{extents, std::array{pitch, std::size_t{4}}};
    return channel < 4 && channel + mapping.required_span_size() <= rgba.size() ? std::optional{Plane{rgba.subspan(channel).data(), mapping}} : std::nullopt;
}
```

Metal textures state their pitch in `bytesPerRow` and host pixmaps in their step, so a row stride of `pitch` floats and a column stride of 4 read one channel, and the size test refuses a pitch and extent that reach past the storage. `std::submdspan` is absent from both libraries, so strided views come from `std::layout_stride::mapping` itself.

- Rows a kernel reads at vector alignment take `std::aligned_accessor<T, N>` once `std::is_sufficiently_aligned<N>(pointer)` holds

## [07]-[KERNELS]

Kernel sets are a `std::variant` of stateless kernel types visited once per span, so each kernel instantiates its own loop with its operation inlined:

```cpp
#include <algorithm>
#include <cmath>
#include <ranges>
#include <span>
#include <variant>

struct Multiply {
    static constexpr auto blend(float under, float over) noexcept -> float { return under * over; }
};

struct Screen {
    static constexpr auto blend(float under, float over) noexcept -> float { return 1.0F - ((1.0F - under) * (1.0F - over)); }
};

struct Darken {
    static constexpr auto blend(float under, float over) noexcept -> float { return std::min(under, over); }
};

using BlendMode = std::variant<Multiply, Screen, Darken>;

inline auto composite(const BlendMode& mode, std::span<float> under, std::span<const float> over, std::span<const float> weights) -> void {
    mode.visit([&](auto kernel) {
        std::ranges::transform(std::views::zip(under, over, weights), under.begin(), [](const auto& samples) {
            const auto [below, above, weight] = samples;
            return std::lerp(below, decltype(kernel)::blend(below, above), weight);
        });
    });
}
```

- Kernels holding inputs (weights, a window, a border) are a struct the loop's template takes by value, its members read in place
- Apple-hosted units call vDSP, vForce, and vImage of Accelerate for each kernel they define, a loop staying for an operation none computes

## [08]-[LANES]

Lanes are Clang vector types, which every build family compiles, as `std::simd` is absent from both libraries. Masks come from a comparison and select through `?:`:

```cpp
#include <algorithm>
#include <array>
#include <bit>
#include <span>

using Lanes = float __attribute__((vector_size(4 * sizeof(float))));

[[nodiscard]] inline auto unassociated(Lanes pixel) noexcept -> Lanes {
    const Lanes alpha = __builtin_shufflevector(pixel, pixel, 3, 3, 3, 3);
    const Lanes color = alpha > Lanes{} ? pixel / alpha : Lanes{};
    return __builtin_shufflevector(color, pixel, 0, 1, 2, 7);
}

inline auto unassociate(std::span<std::array<float, 4>> pixels) noexcept -> void {
    std::ranges::transform(pixels, pixels.begin(), [](const std::array<float, 4>& pixel) { return std::bit_cast<std::array<float, 4>>(unassociated(std::bit_cast<Lanes>(pixel))); });
}
```

`unassociated` divides color by alpha in every lane, keeps zero where alpha is zero, and restores alpha from lane 7 of the joined pair. Apple-hosted units call `vImageUnpremultiplyData_RGBAFFFF` for this pass.

- Floating-point sums keep source order, as no build reassociates them, so a reduction loop runs one lane unless it accumulates explicit lanes
- NEON registers hold 4 floats on arm64, and a wider vector type splits into one operation per register

## [09]-[PARALLEL_PASSES]

Parallel passes split rows into bands writing disjoint outputs, and an accumulating pass gives each band one row of a `bands × bins` buffer merged after the join:

```cpp
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mdspan>
#include <ranges>
#include <span>
#include <stop_token>
#include <thread>
#include <vector>

using Image = std::mdspan<const std::uint8_t, std::dims<2>>;
using Bins = std::mdspan<std::uint32_t, std::dims<2>>;

inline auto count_band(const std::stop_token& stop, Image image, Bins bins, std::size_t band) -> void {
    const auto rows = image.extent(0);
    const auto bands = bins.extent(0);
    for (const auto row : std::views::iota(rows * band / bands, rows * (band + 1) / bands) | std::views::take_while([&](std::size_t) { return !stop.stop_requested(); })) {
        for (const auto column : std::views::indices(image.extent(1))) {
            ++bins[band, image[row, column]];
        }
    }
}

inline auto count(Image image, Bins bins) -> void {
    const auto crew = std::views::indices(bins.extent(0)) | std::views::transform([&](std::size_t band) { return std::jthread{count_band, image, bins, band}; }) | std::ranges::to<std::vector>();
}

[[nodiscard]] inline auto histogram(Image image, std::size_t bands) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> counts(bands * 256);
    count(image, Bins{counts.data(), bands, std::size_t{256}});
    const auto merged = std::span{counts}.first(256);
    for (const auto band : std::views::indices(bands) | std::views::drop(1)) {
        std::ranges::transform(merged, std::span{counts}.subspan(band * 256, 256), merged.begin(), std::plus{});
    }
    counts.resize(256);
    return counts;
}
```

`histogram` counts 8-bit luminance for Darkroom's scopes over one band or more, and `count` returns once its crew joins, before the merge reads any row.

- Band count arrives from the caller and bounds both scratch rows and threads
- One level runs in parallel, bands or the kernel inside them, as both draw on one machine's cores
- `std::hardware_destructive_interference_size` is 256 under Apple clang 21 and 128 under LLVM 23 on arm64 macOS, so a type aligned to it keeps one layout per family and stays off a C face

## [10]-[BINARY_FORMATS]

Formats read each field at its offset in its stated byte order, and a `std::mdspan` with a fixed row width views records in a byte buffer:

```cpp
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <mdspan>
#include <ranges>
#include <span>
#include <vector>

struct Rgb {
    float red;
    float green;
    float blue;
};

[[nodiscard]] constexpr auto little_endian(std::array<std::byte, 4> bytes) noexcept -> std::uint32_t {
    const auto word = std::bit_cast<std::uint32_t>(bytes);
    return std::endian::native == std::endian::little ? word : std::byteswap(word);
}

[[nodiscard]] inline auto shared_exponent(std::span<const std::byte> texels) -> std::vector<Rgb> {
    const std::mdspan<const std::byte, std::extents<std::size_t, std::dynamic_extent, 4>> words{texels.data(), texels.size() / 4};
    return std::views::indices(words.extent(0)) | std::views::transform([&](std::size_t texel) {
               const auto word = little_endian({words[texel, 0], words[texel, 1], words[texel, 2], words[texel, 3]});
               const auto scale = std::ldexp(1.0F, static_cast<int>(word >> 27U) - 24);
               return Rgb{
                   .red = static_cast<float>(word & 0x1FFU) * scale,
                   .green = static_cast<float>((word >> 9U) & 0x1FFU) * scale,
                   .blue = static_cast<float>((word >> 18U) & 0x1FFU) * scale,
               };
           })
           | std::ranges::to<std::vector>();
}
```

`MTLPixelFormatRGB9E5Float` texels hold a 9-bit mantissa per channel and a shared 5-bit exponent biased by 15 in one little-endian word, so each channel is its mantissa times 2 to the exponent minus 24. `std::byteswap` applies only where `std::endian::native` differs from the format's order.

- Headers copy each field's bytes from its offset into a `std::array<std::byte, N>` and read the field through `std::bit_cast`
- Records matching a format's layout and byte order copy out whole through one `std::bit_cast`, as `std::start_lifetime_as_array` is absent from both libraries

## [11]-[ARITHMETIC]

Sizes multiply in the wide type, and an operation that can overflow it goes through a checked member:

```cpp
#include <stdckdint.h>

#include <cstddef>
#include <cstdint>
#include <optional>

[[nodiscard]] constexpr auto bytes_for(std::uint32_t width, std::uint32_t height, std::uint32_t channels) noexcept -> std::optional<std::size_t> {
    std::size_t bytes{};
    return ckd_mul(&bytes, std::uint64_t{width} * height, channels) ? std::nullopt : std::optional{bytes};
}
```

`ckd_mul` is a macro of Clang's `<stdckdint.h>`, and both compilers ship that header.

- Saturating members carry different names: libc++ 22 in Xcode spells `std::add_sat` and `std::saturate_cast`, libc++ 23 `std::saturating_add` and `std::saturating_cast`
- Shared code clamps in the wide type through `std::clamp` before its one narrowing, as neither saturating name compiles in both families

## [12]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                  | [CORRECT_FORM]                                         |
| :-----: | :------------------------------------------------------------ | :----------------------------------------------------- |
|  [01]   | Pointer and length parameters                                 | `std::span`                                            |
|  [02]   | `[(row * width) + column]` index, or a division finding a row | `std::mdspan` indexed `[row, column]`                  |
|  [03]   | Channel copied out of interleaved texels into its own buffer  | `std::layout_stride` plane over the same storage       |
|  [04]   | `reinterpret_cast` of a byte buffer to a record               | `std::bit_cast` of a `std::array<std::byte, N>`        |
|  [05]   | Byte order swapped by shifts per field                        | `std::byteswap` where `std::endian::native` differs    |
|  [06]   | `std::function`, virtual call, or `visit` per element         | Kernel type visited once per span                      |
|  [07]   | Branch per lane on a lane value                               | Comparison mask selecting through `?:`                 |
|  [08]   | Atomic increment or lock per element on a shared total        | Band rows merged after the join                        |
|  [09]   | `new T[]` or a local `std::vector` as scratch per call        | Caller's memory resource, or a member cleared per call |
|  [10]   | `std::string` resized, then filled by a C call                | `resize_and_overwrite`                                 |
|  [11]   | `std::format` into a heap string on a hot path                | `std::format_to_n` into caller storage                 |
|  [12]   | Overflow test written by hand (`a > max / b`)                 | `ckd_add`, `ckd_sub`, `ckd_mul`                        |
|  [13]   | `alignas(64)` against false sharing                           | `alignas(std::hardware_destructive_interference_size)` |
|  [14]   | Pointer or index into a pool reusing its slots                | Slot holding an index and a generation                 |
