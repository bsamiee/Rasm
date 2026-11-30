# [FUNCTIONS]

Covers callables as values, from standard function objects to the entry point specializing them.

## [01]-[COMBINATORS]

Standard function objects call, negate, and project callables, and range adaptor closures compose into one closure value:

```cpp
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

struct Layer {
    std::string name;
    bool visible;
    bool locked;
};

inline constexpr auto editable = std::views::filter(&Layer::visible) | std::views::filter(std::not_fn(&Layer::locked)) | std::views::transform(&Layer::name);

constexpr auto editable_names(std::span<const Layer> layers) -> std::vector<std::string_view> { return layers | editable | std::ranges::to<std::vector<std::string_view>>(); }
```

`editable` composes its adaptors once, and `layers | editable` runs them lazily per element. `std::not_fn` negates a callable a lambda would restate, and member pointers serve as predicate and projection through `std::invoke`.
- `std::invoke` calls every callable form, member pointers included, so generic code calls through it
- `std::identity` is the default projection, and `std::plus<>`, `std::ranges::less`, and their siblings stand for an operator a lambda would restate
- `std::not_fn<f>()` stores no function pointer, and both libc++ releases declare it
- Composition of plain functions is a lambda calling each step in order, as `<functional>` declares no composition or pipe member

## [02]-[FUNCTIONS_AS_DATA]

Generic operations take a function choosing a value as a projection parameter, as `std::ranges` algorithms do, so each statistic passes a function in place of copying the traversal:

```cpp
#include <algorithm>
#include <concepts>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

struct Rgb {
    std::uint8_t red;
    std::uint8_t green;
    std::uint8_t blue;
};

template <std::regular_invocable<const Rgb&> Channel>
constexpr auto mean(std::span<const Rgb> pixels, Channel channel) -> std::optional<double> {
    return pixels.empty() ? std::nullopt : std::optional{std::ranges::fold_left(pixels | std::views::transform(channel), 0.0, std::plus{}) / static_cast<double>(pixels.size())};
}
```

`mean(pixels, &Rgb::green)` averages one channel, and a lambda weighting channels by Rec. 709 luma coefficients (0.2126, 0.7152, 0.0722) averages luminance through the same traversal.

Rows pairing a predicate with a result are a `constexpr` array of aggregates holding a function pointer, as a captureless lambda converts to one in a constant expression and the table needs no allocation or type erasure:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <span>

enum class Refusal : std::uint8_t {
    Empty,
    Open,
    NonManifold,
};

struct MeshFacts {
    std::uint32_t faces;
    std::uint32_t naked_edges;
    std::uint32_t non_manifold_edges;
};

struct Check {
    bool (*violated)(const MeshFacts&);
    Refusal refusal;
};

inline constexpr std::array<Check, 3> printable{{
    {.violated = [](const MeshFacts& mesh) { return mesh.faces == 0; }, .refusal = Refusal::Empty},
    {.violated = [](const MeshFacts& mesh) { return mesh.naked_edges > 0; }, .refusal = Refusal::Open},
    {.violated = [](const MeshFacts& mesh) { return mesh.non_manifold_edges > 0; }, .refusal = Refusal::NonManifold},
}};

constexpr auto first_violation(const MeshFacts& mesh, std::span<const Check> checks) -> std::optional<Refusal> {
    const auto found = std::ranges::find_if(checks, [&mesh](auto violated) { return violated(mesh); }, &Check::violated);
    return found == checks.end() ? std::nullopt : std::optional{found->refusal};
}
```

`first_violation(facts, printable)` checks a mesh for 3D printing against facts `ON_Mesh::IsClosed` and `ON_Mesh::IsManifold` state. Row order is part of its meaning, and `std::nullopt` is an explicit fallback making the decision total.
- `std::ranges::all_of` over rules stating what valid input satisfies stops at the first failure and answers `true` for an empty set
- `std::ranges::any_of` over rules describing a violation stops at the first one found and answers `false` for an empty set
- Rows needing data hold it in a field their function pointer receives, as each capturing lambda has a type of its own
- Returned lambdas narrow a wide object to one operation its consumer calls, holding the object by an init-capture

## [03]-[SPECIALIZATION]

`std::bind_front` fixes leading arguments and returns a function of the rest:

```cpp
#include <algorithm>
#include <functional>
#include <span>

struct Point3d {
    double x;
    double y;
    double z;
};

constexpr auto coincident(double tolerance, Point3d left, Point3d right) noexcept -> bool {
    const auto dx = left.x - right.x;
    const auto dy = left.y - right.y;
    const auto dz = left.z - right.z;
    return (dx * dx) + (dy * dy) + (dz * dz) <= tolerance * tolerance;
}

constexpr auto degenerate(std::span<const Point3d> polyline, double tolerance) noexcept -> bool {
    return std::ranges::adjacent_find(polyline, std::bind_front(coincident, tolerance)) != polyline.end();
}
```

`std::bind_front(coincident, tolerance)` is a binary predicate `adjacent_find` calls, with the document's absolute tolerance fixed once, and `degenerate` finds consecutive polyline vertices closer than it. A lambda restating both points to fix the tolerance goes.
- `std::bind_front` and `std::bind_back` store decayed copies of their bound arguments, and a bound `std::cref(value)` borrows a value outliving the returned function
- `std::bind_back` fixes trailing arguments of a foreign function taking its fixed argument last
- `std::bind_front<coincident>(tolerance)` stores no function pointer and exists in LLVM 23's libc++ alone, as libc++ 22 in Xcode defines `__cpp_lib_bind_front` as `202306L` with no such overload
- `std::bind` and its placeholders go, as a bound object discards extra call arguments silently and calls a nested bind expression before the outer function
- Curried form (a lambda returned per argument) stays for a consumer receiving one argument per call
- Lambdas fix a middle argument or reorder arguments, naming each parameter they forward

## [04]-[ADAPTERS]

Callables pass by name only as objects, so algorithm function objects and transparent operators pass directly, and a lambda lifts an overloaded or standard function:

```cpp
#include <algorithm>
#include <cmath>
#include <optional>
#include <span>

constexpr auto worst(std::span<const float> residuals) noexcept -> std::optional<float> {
    return residuals.empty() ? std::nullopt : std::optional{std::ranges::max(residuals, {}, [](float residual) { return std::abs(residual); })};
}
```

`worst` returns the residual farthest from zero with its sign, as a comparison against a golden image reports it. `std::abs` holds one overload per arithmetic type and is a standard function no program takes the address of, so a projection lambda calls it.
- Standard functions outside the designated addressable set are called, never passed, as `&std::sqrt`, `std::tolower`, or `std::max` as an argument is unspecified or ill-formed (`[namespace.std]`)
- Overloaded names and function templates are no object, and a lambda calling one passes in its place
- Algorithm function objects (`std::ranges::max`, `std::ranges::find`), customization point objects (`std::ranges::begin`), and transparent operators (`std::plus<>`) pass by name
- Member function and data member pointers pass wherever a callee calls through `std::invoke` (projections, `std::bind_front`, `std::not_fn`), and `std::mem_fn` adds nothing there
- Argument order changes in a lambda forwarding to the original, as `<functional>` declares no `flip`

## [05]-[COMPOSITION_ROOT]

Consumers take each dependency as the narrowest callable they call, and an entry point (`main`, a plug-in's load, a module's startup) builds each once and passes it:

```cpp
#include <concepts>
#include <functional>
#include <optional>
#include <type_traits>
#include <utility>

struct Point3d {
    double x;
    double y;
    double z;
};

template <std::regular_invocable<Point3d> Constrain, std::invocable<Point3d> Snap, std::invocable<Point3d> Commit>
    requires std::same_as<std::invoke_result_t<Constrain, Point3d>, Point3d> && std::same_as<std::invoke_result_t<Snap, Point3d>, std::optional<Point3d>>
class Drag {
public:
    constexpr Drag(Constrain constrain, Snap snap, Commit commit)
        : constrain_{std::move(constrain)}, snap_{std::move(snap)}, commit_{std::move(commit)} {}

    constexpr auto operator()(Point3d cursor) -> void {
        const auto constrained = std::invoke(constrain_, cursor);
        std::invoke(commit_, std::invoke(snap_, constrained).value_or(constrained));
    }

private:
    Constrain constrain_;
    Snap snap_;
    Commit commit_;
};
```

`Drag` stores its callables as type parameters, so each call is direct, and class template argument deduction names them at construction. A grip handler builds one per gesture, `Drag drag{std::bind_front(onto, plane), std::bind_front(snapped, snaps), std::bind_front(moved, grip)};`, with `onto`, `snapped`, and `moved` the host-facing functions it binds.
- Consumers needing one operation take one callable, never an interface holding it beside operations they never call
- Composition is function application at the entry point, with no container, locator, or registry resolving a dependency by type or name
- Hosts and suites pass their own callables to one consumer, with no single-implementation interface between them
