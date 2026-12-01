# [MEMORY]

Covers where data sits and how hot passes read it, from storage and field layout to kernels, lanes, parallel accumulation, byte formats, and checked sizes.

## [01]-[STORAGE]

Storage comes from the shortest lifetime covering every read of it:

| [INDEX] | [LIFETIME]                           | [STORAGE]                                                         |
| :-----: | :----------------------------------- | :---------------------------------------------------------------- |
|  [01]   | One call, size fixed at compile time | `std::array<T, N>` local                                          |
|  [02]   | One call, size from its data         | `std::pmr` container over the caller's memory resource            |
|  [03]   | Each call of a repeated operation    | Member container cleared per call, capacity kept                  |
|  [04]   | Each event of an engine              | Member `std::pmr::monotonic_buffer_resource` over a member buffer |
|  [05]   | One share of a parallel loop         | Local of the function each share calls                            |

- `std::pmr::monotonic_buffer_resource::release()` frees upstream chunks and rewinds the initial buffer, so an event fitting it allocates nothing
- Use `references/ownership.md` for functions taking their caller's memory resource

## [02]-[LAYOUT]

Fields sit in descending alignment, as each field pads to its own alignment:

```cpp
#include <cstdint>

namespace native {

struct Loose {
    bool selected;
    double depth;
    std::uint16_t grip;
    std::uint32_t object;
};

struct Dense {
    double depth;
    std::uint32_t object;
    std::uint16_t grip;
    bool selected;
};

static_assert(sizeof(Loose) == 24 && sizeof(Dense) == 16);

}
```

Both hold one pick candidate: its depth as `ON_PickPoint::m_depth` states it, the object's runtime serial, a grip index, and its selection. `Loose` pads 7 bytes before `depth` and 2 before `object`, and `Dense` drops both. `clang++ -std=c++2c -c -o /dev/null -Xclang -fdump-record-layouts-complete <file>` prints each field's offset and each complete record's size and alignment, and `-Wpadded` names each padding the compiler adds.

## [03]-[COLUMNS]

Fields a pass reads without their neighbors are one array each, behind a type keeping their lengths equal:

```cpp
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <span>
#include <vector>

namespace native {

struct Point3f {
    float x;
    float y;
    float z;
};

struct Vector3f {
    float x;
    float y;
    float z;
};

class Mesh {
public:
    auto add(Point3f vertex, Vector3f normal, std::uint32_t color) -> void {
        vertices_.push_back(vertex);
        normals_.push_back(normal);
        colors_.push_back(color);
    }

    template <typename Self>
    auto vertices(this Self& self [[clang::lifetimebound]]) noexcept {
        return std::span{self.vertices_};
    }

private:
    std::vector<Point3f> vertices_;
    std::vector<Vector3f> normals_;
    std::vector<std::uint32_t> colors_;
};

inline auto measure(const Mesh& mesh, Point3f grip, float radius, std::span<float> distances) -> void {
    const auto vertices = mesh.vertices();
    const auto destination = distances.first(vertices.size());
    std::ranges::transform(vertices, destination.begin(), [grip, radius](const Point3f& vertex) { return std::hypot(vertex.x - grip.x, vertex.y - grip.y, vertex.z - grip.z) / radius; });
}

}
```

openNURBS stores `ON_Mesh` vertices, normals, and colors the same way, in `m_V`, `m_N`, and `m_C`. `measure` writes each vertex's distance from a grip as a fraction of the falloff radius and loads positions alone, where an array of whole vertices carries each normal and color through the cache beside its position. `first(vertices.size())` traps under libc++ hardening where the caller's destination is short.

- Fields a hot pass never reads (a name, a creation time) sit in another column or behind an index, off each cache line the pass loads

## [04]-[HANDLES]

References into a pool reusing its slots are an index with a generation:

```cpp
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <type_traits>
#include <utility>
#include <vector>

namespace native {

struct Handle {
    std::uint32_t index;
    std::uint32_t generation;
};

enum class Refusal : std::uint8_t {
    Missing,
    Outside,
    Declined,
};

template <typename Value>
    requires std::is_nothrow_move_constructible_v<Value>
class Pool {
public:
    template <std::invocable<Handle> Make>
        requires std::convertible_to<std::invoke_result_t<Make, Handle>, std::expected<Value, Refusal>>
    constexpr auto add(Make make) -> std::expected<Handle, Refusal> {
        const std::optional<std::uint32_t> index = reserve();
        if (!index) {
            return std::unexpected{Refusal::Outside};
        }
        const Handle handle{.index = *index, .generation = slots_[*index].generation};
        const Reservation reservation{*this, *index};
        std::expected<Value, Refusal> made = std::invoke(std::move(make), handle);
        return std::move(made).transform([this, handle](Value value) noexcept {
            slots_[handle.index].value.emplace(std::move(value));
            return handle;
        });
    }

    constexpr auto find(Handle handle) noexcept [[clang::lifetimebound]] -> std::expected<std::reference_wrapper<Value>, Refusal> {
        if (handle.index >= slots_.size()) {
            return std::unexpected{Refusal::Missing};
        }
        auto& slot = slots_[handle.index];
        return slot.generation == handle.generation && slot.value ? std::expected<std::reference_wrapper<Value>, Refusal>{*slot.value} : std::unexpected{Refusal::Missing};
    }

    constexpr auto contains(Handle handle) const noexcept -> bool {
        return handle.index < slots_.size() && slots_[handle.index].generation == handle.generation && slots_[handle.index].value.has_value();
    }

    constexpr auto remove(Handle handle) noexcept -> std::expected<void, Refusal> {
        if (!contains(handle)) {
            return std::unexpected{Refusal::Missing};
        }
        vacate(handle.index);
        return {};
    }

    constexpr auto release(Handle handle) noexcept -> void {
        if (contains(handle)) {
            vacate(handle.index);
        }
    }

private:
    struct Slot {
        std::optional<Value> value;
        std::uint32_t generation{1U};
        std::optional<std::uint32_t> next;
    };

    class Reservation {
    public:
        constexpr Reservation(Pool& pool, std::uint32_t index) noexcept
            : pool_{pool}, index_{index} {}

        Reservation(const Reservation&) = delete("a reservation returns its slot once");
        Reservation(Reservation&&) = delete("a reservation returns its slot once");
        auto operator=(const Reservation&) -> Reservation& = delete("a reservation returns its slot once");
        auto operator=(Reservation&&) -> Reservation& = delete("a reservation returns its slot once");

        constexpr ~Reservation() {
            if (!pool_.slots_[index_].value) {
                pool_.vacate(index_);
            }
        }

    private:
        Pool& pool_;
        std::uint32_t index_;
    };

    constexpr auto reserve() -> std::optional<std::uint32_t> {
        if (!free_ && std::in_range<std::uint32_t>(slots_.size())) {
            slots_.emplace_back();
            free_ = static_cast<std::uint32_t>(slots_.size() - 1);
        }
        if (!free_) {
            return std::nullopt;
        }
        const std::uint32_t index = *free_;
        free_ = slots_[index].next;
        return index;
    }

    constexpr auto vacate(std::uint32_t index) noexcept -> void {
        Slot& slot = slots_[index];
        std::optional<Value> taken = std::exchange(slot.value, std::nullopt);
        slot.generation += 1U;
        if (slot.generation != std::numeric_limits<std::uint32_t>::max()) {
            slot.next = std::exchange(free_, index);
        }
        taken.reset();
    }

    std::vector<Slot> slots_;
    std::optional<std::uint32_t> free_;
};

static_assert([] {
    Pool<std::uint32_t> pool;
    const auto first = pool.add([](Handle) { return std::uint32_t{7}; });
    const auto removed = pool.remove(*first);
    const auto refused = pool.add([](Handle) -> std::expected<std::uint32_t, Refusal> { return std::unexpected{Refusal::Declined}; });
    const auto second = pool.add([](Handle handle) { return handle.generation; });
    pool.release(*first);
    return !pool.find(Handle{}) && removed && refused.error() == Refusal::Declined && pool.remove(*first).error() == Refusal::Missing && second->index == first->index
           && pool.find(*second)->get() == 3U;
}());

}
```

`add` takes a slot off the free list before it calls its factory with that slot's handle, so an engine calling back with its own handle is built holding it, and an `add` the factory makes takes another slot. Factories return a value or a refusal, and `Reservation` gives back a slot its factory left empty, through a refusal or a throw, with its generation advanced, so the handle that factory saw names nothing. `add` refuses `Outside` once every 32-bit index names a slot. Handles survive growth of `slots_`, and `find` answers `Missing` once a handle's slot empties or takes a later value. Generations start at 1, so a zeroed handle (a C# `default`) names nothing, and a slot whose generation reaches its maximum retires, so no generation a stale holder keeps comes back. Freed slots chain from `free_` through `next` into the list `add` takes from first, so `remove` and `release` allocate nothing and stay `noexcept`. Both finish their bookkeeping before a value's destructor runs, so a destructor entering its pool again finds it consistent.

- `release` serves owners' destructors, where `bugprone-unused-return-value` refuses discarding `remove`'s outcome, and ignores a stale handle
- `contains` tests a handle with no borrow, so a caller reads its pool again after a callback that can remove what it held
- References `find` returns end at the next `add`, which can relocate every value, and holders keep the handle in their place
- Values whose address a host keeps (an engine Rhino calls) sit in the pool as `std::unique_ptr`, so relocation moves the owner alone
- Values move without throwing (`std::is_nothrow_move_constructible_v`), as `vacate` moves each one out inside `noexcept`

## [05]-[SCRATCH]

Text a frame draws formats into storage on the stack or its caller's, and a hot path builds no heap string:

```cpp rhino
#include <array>
#include <format>
#include <iterator>

namespace native {

inline auto draw_rise(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& at, double rise) -> void {
    std::array<wchar_t, 16> label{};
    std::format_to_n(label.begin(), std::ssize(label) - 1, L"{:.4g}", rise);
    pipeline.DrawDot(at, label.data());
}

}
```

`CRhinoDisplayPipeline::DrawDot` reads NUL-terminated text, so `format_to_n` stops one element short of the value-initialized array, whose last element ends the text. `{:.4g}` writes 11 characters at most (`-1.235e+308`), so a grip's rise label draws each frame from 16 wide characters on the stack.

- Formats with no width bound test the result's `size` against the buffer, and a longer text is a refusal
- Strings a C call fills grow through `resize_and_overwrite`, which skips the zero fill and keeps the length its operation returns
- Reused scratch refills through `clear` and `append_range` over its producing view, as `resize` zero-fills each element it adds
- Kernels write their caller's destination directly, and one copy precedes a stage overwriting an input a later stage reads

## [06]-[VIEWS]

Views reshape storage in place of copying it, and a strided mapping selects one channel of interleaved texels:

```cpp
#include <array>
#include <cstddef>
#include <mdspan>
#include <optional>
#include <span>

namespace imaging {

using Plane = std::mdspan<float, std::dims<2>, std::layout_stride>;

inline auto plane_of(std::span<float> rgba, std::dims<2> extents, std::size_t pitch, std::size_t channel) -> std::optional<Plane> {
    const std::layout_stride::mapping<std::dims<2>> mapping{extents, std::array{pitch, std::size_t{4}}};
    return channel < 4 && channel + mapping.required_span_size() <= rgba.size() ? std::optional{Plane{rgba.subspan(channel).data(), mapping}} : std::nullopt;
}

}
```

Metal's `getBytes:bytesPerRow:fromRegion:mipmapLevel:` writes texture rows `bytesPerRow` apart, so a row stride of `pitch` floats and a column stride of 4 read one channel, and the size test refuses a channel, pitch, or extent reaching past the storage.

- Column-major sources take `std::layout_left`, so `[row, column]` reads them in place
- Rows read at vector alignment take `std::aligned_accessor<T, N>` once `std::is_sufficiently_aligned<N>(pointer)` holds, as each access assumes it

## [07]-[KERNELS]

Kernel sets are a `std::variant` of stateless kernel types visited once per span, so each kernel instantiates its own loop with its operation inlined:

```cpp
#include <algorithm>
#include <concepts>
#include <span>
#include <variant>

namespace native {

template <typename Kernel>
concept FalloffKernel = requires(float distance) {
    { Kernel::weight(distance) } -> std::same_as<float>;
};

struct Linear {
    static constexpr auto weight(float distance) noexcept -> float { return 1.0F - distance; }
};

struct Smooth {
    static constexpr auto weight(float distance) noexcept -> float { return 1.0F - (distance * distance * (3.0F - (2.0F * distance))); }
};

struct Sharp {
    static constexpr auto weight(float distance) noexcept -> float { return (1.0F - distance) * (1.0F - distance); }
};

using Falloff = std::variant<Linear, Smooth, Sharp>;

inline auto weigh(const Falloff& falloff, std::span<float> distances) -> void {
    falloff.visit([distances]<FalloffKernel Kernel>(Kernel) { std::ranges::transform(distances, distances.begin(), [](float distance) { return Kernel::weight(std::clamp(distance, 0.0F, 1.0F)); }); });
}

}
```

`weigh` replaces each distance `measure` wrote with its falloff weight, 1 at the grip and 0 from the radius out. Its arm names the kernel through a template parameter list constrained by `FalloffKernel`, so an alternative lacking `weight` fails the constraint and `visit` stops compiling, as an arm per type would. A `std::function` or virtual call per vertex keeps the loop from inlining and vectorizing its operation.

- Apple-hosted units call Accelerate's vDSP, vForce, and vImage for each kernel those define, a loop staying for an operation none computes

## [08]-[LANES]

Lanes are Clang vector types (`vector_size`), and masks come from a comparison selecting through `?:`:

```cpp
#include <algorithm>
#include <array>
#include <bit>
#include <span>

namespace imaging {

using Lanes = float __attribute__((vector_size(4 * sizeof(float))));

inline auto unpremultiply(Lanes pixel) noexcept -> Lanes {
    const Lanes alpha = __builtin_shufflevector(pixel, pixel, 3, 3, 3, 3);
    const Lanes color = alpha > Lanes{} ? pixel / alpha : Lanes{};
    return __builtin_shufflevector(color, pixel, 0, 1, 2, 7);
}

inline auto unpremultiply(std::span<std::array<float, 4>> pixels) noexcept -> void {
    std::ranges::transform(pixels, pixels.begin(), [](const std::array<float, 4>& pixel) { return std::bit_cast<std::array<float, 4>>(unpremultiply(std::bit_cast<Lanes>(pixel))); });
}

}
```

`unpremultiply` divides color by alpha in every lane, keeps zero where alpha is zero, and restores alpha from lane 7 of the joined pair, as `__builtin_shufflevector` numbers the second vector's lanes after the first's. Apple-hosted units call `vImageUnpremultiplyData_RGBAFFFF` for this pass.

- Floating-point sums keep source order, as no build reassociates them, so a reduction loop runs one lane unless it accumulates explicit lanes
- NEON registers hold 4 floats on arm64, and a wider vector type splits into one operation per register

## [09]-[PARALLEL_ACCUMULATION]

Parallel passes accumulate into a local per share and merge it once that share ends, so no thread writes a common total per element:

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <mdspan>
#include <ranges>
#include <span>
#include <vector>

namespace imaging {

namespace {

using Levels = std::mdspan<const std::uint8_t, std::dims<2>>;

template <stdexec::scheduler Scheduler>
auto histogram(Scheduler scheduler, Levels image, std::span<std::uint32_t, 256> counts) {
    return stdexec::schedule(scheduler) | stdexec::bulk_chunked(stdexec::par, image.extent(0), [image, counts](std::size_t first, std::size_t last) noexcept {
               std::array<std::uint32_t, 256> share{};
               for (const auto row : std::views::iota(first, last)) {
                   for (const auto column : std::views::indices(image.extent(1))) {
                       ++share[image[row, column]];
                   }
               }
               for (const auto [count, total] : std::views::zip(share, counts)) {
                   std::atomic_ref<std::uint32_t>{total}.fetch_add(count, std::memory_order_relaxed);
               }
           });
}

}

}

auto main() -> int try {
    exec::static_thread_pool pool;
    const std::vector<std::uint8_t> pixels(1080UZ * 1920UZ, std::uint8_t{128});
    std::array<std::uint32_t, 256> counts{};
    return stdexec::sync_wait(imaging::histogram(pool.get_scheduler(), imaging::Levels{pixels.data(), 1080UZ, 1920UZ}, counts)) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`histogram` adds the 8-bit level counts of an image to `counts`. `exec::static_thread_pool` calls the function `bulk_chunked` takes once per thread with an even share of the rows, so each share counts into an array on its own stack and adds each bin to `counts` once, 256 atomic adds per share in place of one per pixel. Integer adds reach one total in any order, and the loop's completion orders every add before its caller reads `counts`, so each add is relaxed.

- Floating-point totals take one row per band of a count their caller fixes, summed in band order after the loop, as shares vary with core count
- One level runs in parallel, the shares or the kernel inside them, as both draw on one machine's cores
- `std::hardware_destructive_interference_size` is 256 under Apple clang 21 and 128 under LLVM 23 on arm64 macOS, where `hw.cachelinesize` is 128
- Types aligned to `std::hardware_destructive_interference_size` take one layout per compiler, so none crosses a C face or passes between compilers
- Use `references/concurrency.md` for the loop form each unit takes and the scheduler reaching it

## [10]-[BINARY_FORMATS]

Formats read each field at its offset in its stated byte order, from bytes a bounds test reached:

```cpp
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

namespace imaging {

struct Chunk {
    std::array<std::byte, 4> type;
    std::span<const std::byte> data;
};

constexpr auto big_endian(std::span<const std::byte, 4> field) noexcept -> std::uint32_t {
    const auto word = std::bit_cast<std::uint32_t>(std::array{field[0], field[1], field[2], field[3]});
    if constexpr (std::endian::native == std::endian::big) {
        return word;
    } else {
        return std::byteswap(word);
    }
}

constexpr auto chunk_at(std::span<const std::byte> stream, std::size_t offset) noexcept -> std::optional<Chunk> {
    if (offset > stream.size() || stream.size() - offset < 12) {
        return std::nullopt;
    }
    const auto header = stream.subspan(offset).first<8>();
    const auto body = stream.subspan(offset + 8);
    const std::size_t length = big_endian(header.first<4>());
    return length > body.size() - 4 ? std::nullopt : std::optional{Chunk{.type = {header[4], header[5], header[6], header[7]}, .data = body.first(length)}};
}

}
```

PNG stores each integer wider than a byte in network byte order, and a chunk holds its data's length, a 4-byte type, the data, and a CRC-32. `chunk_at` refuses an offset or a length reaching past the stream before it reads the data, and `big_endian` swaps on every little-endian target. `if constexpr` drops the arm a target never runs, where a conditional expression on `std::endian::native` leaves an arm `-Wunreachable-code` reports on every target.

- Records matching a format's layout and byte order copy out through one `std::bit_cast`, as a `reinterpret_cast` reads an object no lifetime began

## [11]-[ARITHMETIC]

Sizes an input decides go through a checked operation returning an outcome:

```cpp
#include <stdckdint.h>

#include <cstddef>
#include <cstdint>
#include <optional>

namespace native {

struct MeshBytes {
    std::size_t positions;
    std::size_t indices;
};

constexpr auto mesh_bytes(int vertices, int faces) noexcept -> std::optional<MeshBytes> {
    MeshBytes bytes{.positions = 0, .indices = 0};
    return ckd_mul(&bytes.positions, vertices, 3 * sizeof(float)) || ckd_mul(&bytes.indices, faces, 4 * sizeof(std::uint32_t)) ? std::nullopt : std::optional{bytes};
}

static_assert(!mesh_bytes(-1, 0) && mesh_bytes(4, 1)->positions == 48 && mesh_bytes(4, 1)->indices == 16);

}
```

`ON_Mesh::VertexCount()` and `FaceCount()` return `int`, and `ckd_mul` computes each product exactly before testing it against `std::size_t`, so a negative count fails the test an overflowing one does, with no `std::in_range` before it. Each face takes four indices, as `ON_MeshFace` repeats a triangle's third index in its fourth. `ckd_add`, `ckd_sub`, and `ckd_mul` are macros of the `<stdckdint.h>` both compilers ship, each over its `__builtin_*_overflow`.

- Products no input can overflow multiply in the wide type, each operand widened first (`std::uint64_t{width} * height`)
- Channel values a format bounds clamp in the wide type through `std::clamp` before their one narrowing

## [12]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                 | [CORRECT_FORM]                                         |
| :-----: | :----------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Array of records a pass reads one field of                   | Column per field behind one type                       |
|  [02]   | Channel copied out of interleaved texels into its own buffer | `std::layout_stride` plane over the same storage       |
|  [03]   | `reinterpret_cast` of a byte buffer to a record              | `std::bit_cast` of a `std::array<std::byte, N>`        |
|  [04]   | Byte order swapped by shifts, or by `?:` on the native order | `std::byteswap` under `if constexpr`                   |
|  [05]   | `std::function`, virtual call, or `visit` per element        | Kernel type visited once per span                      |
|  [06]   | Branch per lane on a lane value                              | Comparison mask selecting through `?:`                 |
|  [07]   | Atomic increment or lock per element on a shared total       | Local per share, merged once per share                 |
|  [08]   | Floating-point total merged per thread share                 | Caller's band rows, merged in band order               |
|  [09]   | `new T[]` or a local `std::vector` as scratch per call       | Caller's memory resource, or a member cleared per call |
|  [10]   | `resize`, then overwrite, of reused scratch                  | `clear`, then `append_range`                           |
|  [11]   | `std::string` resized, then filled by a C call               | `resize_and_overwrite`                                 |
|  [12]   | `std::format` into a heap string on a hot path               | `std::format_to_n` into stack or caller storage        |
|  [13]   | Overflow or sign test written by hand (`a > max / b`)        | `ckd_add`, `ckd_sub`, `ckd_mul`                        |
|  [14]   | `alignas(64)` against false sharing                          | `alignas(std::hardware_destructive_interference_size)` |
|  [15]   | Pointer or index into a pool reusing its slots               | Handle holding an index and a generation               |
|  [16]   | Generation 0 on a live slot                                  | Generations from 1, a zeroed handle naming nothing     |
