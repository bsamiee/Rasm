import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/fixtures';

const { it } = Workspace;
const { configuredGraph, presets } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const tree = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(libs/core)\n',
    'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nadd_library(fixture_core STATIC core.cpp)\n',
    'libs/core/core.cpp': 'int *none() { return 0; }\n',
};
const runtimeBinding = process.platform === 'win32' ? { header: 'windows.h', lookup: 'GetProcAddress', handle: 'HMODULE' } : { header: 'dlfcn.h', lookup: 'dlsym', handle: 'void*' };

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('custom Clang-tidy diagnostics', () => {
    it.for(
        [
            {
                rule: 'object-pointer-bit-cast',
                unit: 'bit-cast.cpp',
                source: `#include <bit>
struct Frame {};
struct Surface {};
auto reinterpret_frame(Frame* value) { return std::bit_cast<Surface*>(value); } // diagnostic
auto preserve_representation(float value) { return std::bit_cast<unsigned>(value); }
auto convert_callback(void (*callback)(Frame&)) { return std::bit_cast<void (*)(Surface&)>(callback); }
`,
            },
            {
                rule: 'member-visit',
                unit: 'visit.cpp',
                source: `#include <variant>
struct Visitor { auto operator()(auto... values) const { return (values + ...); } };
auto one(std::variant<int, double> value) { return std::visit<double>(Visitor{}, value); } // diagnostic
auto pair(std::variant<int, double> first, std::variant<int, double> second) { return std::visit<double>(Visitor{}, first, second); }
auto member(std::variant<int, double> value) { return value.visit<double>(Visitor{}); }
`,
            },
            {
                rule: 'variant-access',
                unit: 'alternatives.cpp',
                source: `#include <array>
#include <variant>
auto alternative(std::variant<int, double>& value) { return std::get<0>(value); } // diagnostic
auto maybe_alternative(const std::variant<int, double>& value) { return std::get_if<double>(&value); } // diagnostic
auto coordinate(const std::array<int, 2>& value) { return std::get<0>(value); }
auto get_if(const std::array<int, 2>*) -> int;
auto local(const std::array<int, 2>& value) { return get_if(&value); }
`,
            },
            {
                rule: 'type-test',
                unit: 'variant-test.cpp',
                source: `#include <variant>
auto active(std::variant<int, double> value) { return value.index(); } // diagnostic
auto holds(std::variant<int, double> value) { return std::holds_alternative<double>(value); } // diagnostic
struct Cursor { auto index() const -> int; };
auto position(Cursor cursor) { return cursor.index(); }
`,
            },
            {
                rule: 'rtti',
                unit: 'type-query.cpp',
                source: `#include <typeinfo>
struct Shape { virtual ~Shape() = default; };
struct Circle : Shape {};
auto narrow(Shape* shape) { return dynamic_cast<Circle*>(shape); } // diagnostic
auto kind(Shape& shape) -> const std::type_info& { return typeid(shape); } // diagnostic
auto read_kind(const std::type_info& kind) { return kind.name(); }
auto upcast(Circle* circle) { return static_cast<Shape*>(circle); }
`,
            },
            {
                rule: 'const-cast',
                unit: 'const-cast.cpp',
                source: `#include <stdlib.h>
auto exposed(const void* allocation) { return const_cast<void*>(allocation); } // diagnostic
void release(void*);
void local(const void* allocation) { release(const_cast<void*>(allocation)); } // diagnostic
void foreign(const void* allocation) { free(const_cast<void*>(allocation)); }
`,
            },
            {
                rule: 'unscoped-enum',
                unit: 'enum-scope.cpp',
                source: `#include <cstdint>
enum Parsed { parsed, rejected }; // diagnostic
enum class Decode : std::uint8_t { parsed, rejected };
extern "C" { enum wire_state { wire_ready, wire_closed }; }
`,
            },
            {
                rule: 'function-name',
                unit: 'function-name.cpp',
                source: `auto FindSegment(int address) -> int; // diagnostic
auto find_segment(int address) -> int;
struct Offset {
    int value;
    friend auto operator+(Offset left, Offset right) -> Offset { return {left.value + right.value}; }
};
`,
            },
            {
                rule: 'type-name',
                unit: 'type-name.cpp',
                source: `#include <cstdint>
struct local_node {}; // diagnostic
struct Local_node {};
extern "C" {
    struct WireNode; // diagnostic
    struct wire_node;
    auto receive(struct wire_node*) -> void;
}
struct wire_node { std::uint32_t offset; };
`,
            },
            {
                rule: 'union-access',
                unit: 'union-field.cpp',
                source: `union Word { unsigned bits; float value; };
auto project(const Word& word) { return word.bits; } // diagnostic
auto indirect(const Word* word) { return word->bits; } // diagnostic
struct Register { unsigned bits; };
auto ordinary(const Register& word) { return word.bits; }
extern "C" { union wire_word { unsigned bits; float value; }; }
auto wire(const wire_word& word) { return word.bits; }
`,
            },
            {
                rule: 'index-sequence',
                unit: 'indices.cpp',
                source: `#include <utility>
template<class... Items> auto ordinals(Items...) {
    return std::index_sequence_for<Items...>{}; // diagnostic
}
template<class... Items> auto count(Items...) { return sizeof...(Items); }
template<unsigned... N> struct index_sequence {};
auto layout() { return index_sequence<4, 2, 9>{}; }
`,
            },
            {
                rule: 'leading-return',
                unit: 'return-style.cpp',
                source: `#include <cstdint>
std::uint32_t decode(int input); // diagnostic
auto parse(int input) -> std::uint32_t;
auto inferred(int input) { return input; }
extern "C" std::uint32_t wire_read(int input);
`,
            },
            {
                rule: 'nullable-pointer',
                unit: 'borrow.cpp',
                source: `#include <cstddef>
#include <functional>
#include <optional>
#include <span>
auto mutate(int* value) -> void; // diagnostic
auto lookup(int id) -> int*; // diagnostic
auto prefer(int& value) -> void;
auto borrow(int* value) -> std::optional<std::reference_wrapper<int>>;
auto view(int* buffer, std::size_t count) -> std::span<int>;
auto misplaced(std::size_t count, int* buffer) -> std::span<int>; // diagnostic
extern "C" auto open(int* input) -> int*;
`,
            },
            {
                rule: 'pair-signature',
                unit: 'aggregate.cpp',
                source: `#include <array>
#include <tuple>
#include <type_traits>
#include <utility>
auto bounds() -> std::pair<int, float>; // diagnostic
auto draw(const std::tuple<int, float>& edge) -> void; // diagnostic
struct Row { std::array<std::pair<int, float>, 3> spans; }; // diagnostic
struct Span { int start; float extent; };
auto draw(const Span& edge) -> void;
auto alternatives() -> std::type_identity<std::tuple<int, float>>;
`,
            },
            {
                rule: 'sentinel-return',
                unit: 'sentinel.cpp',
                source: `#include <optional>
#include <string_view>
auto missing() -> int { return (-1); } // diagnostic
auto no_match() -> std::string_view::size_type { return std::string_view::npos; } // diagnostic
auto lookup() -> std::optional<int> { return std::nullopt; }
auto compare(int delta) -> int { return -delta; }
extern "C" auto wire_missing() -> int { return -1; }
`,
            },
            {
                rule: 'discarded-result',
                unit: 'discarded.cpp',
                source: `#include <array>
#include <optional>
#include <tuple>
auto sample() -> int;
auto update() -> void;
auto writable() -> int&;
auto find() -> std::optional<int>;
constexpr auto key() -> int { return 9; }
auto consumed(bool ready, int selected, const std::array<int, 3>& values) -> int {
    sample(); // diagnostic
    static_cast<void>(sample()); // diagnostic
    std::ignore = sample(); // diagnostic
    for (sample(); // diagnostic
         ready;
         sample()) { break; } // diagnostic
    if (ready) sample(); // diagnostic
    else sample(); // diagnostic
    for (; ready;) sample(); // diagnostic
    for (int value : values) sample(); // diagnostic
    while (ready) sample(); // diagnostic
    do sample(); while (ready); // diagnostic
    switch (selected) {
        case key():
            sample(); // diagnostic
            break;
        default:
            sample(); // diagnostic
    }
    retry: sample(); // diagnostic
    if (sample()) update();
    update();
    writable() = 8;
    find();
    return sample();
}
`,
            },
            {
                rule: 'throw-expression',
                unit: 'throw.cpp',
                source: `#include <expected>
enum class Failure { invalid };
auto exception() -> int { throw Failure::invalid; } // diagnostic
auto rethrow() -> void { throw; } // diagnostic
auto refused() -> std::expected<int, Failure> { return std::unexpected(Failure::invalid); }
`,
            },
            {
                rule: 'throwing-member',
                unit: 'throwing-member.cpp',
                source: `#include <charconv>
#include <optional>
#include <string>
#include <vector>
auto endpoint(const std::vector<int>& values) { return values.at(0); } // diagnostic
auto count(const std::optional<int>& value) { return value.value(); } // diagnostic
auto ordinal(const std::string& text) { return std::stoi(text); } // diagnostic
auto fallback(const std::optional<int>& value) { return value.value_or(4); }
struct Memo { auto value() const -> int; auto at(int) const -> int; };
auto member(const Memo& memo) { return memo.value() + memo.at(0); }
`,
            },
            {
                rule: 'static-local-state',
                unit: 'local-state.cpp',
                source: `#include <cstdint>
auto next() {
    static std::uint64_t count{}; // diagnostic
    return ++count;
}
auto limit(std::uint64_t start) {
    static const auto limit = start; // diagnostic
    return limit;
}
auto budget(std::uint64_t start) {
    static constexpr auto capacity = std::uint64_t{24};
    const auto limit = start;
    return capacity + limit;
}
`,
            },
            {
                rule: 'lambda-state',
                unit: 'lambda-state.cpp',
                source: `auto next(int count) { return [count]() mutable { return ++count; }; } // diagnostic
auto read(int count) { return [count] { return count; }; }
auto seed() { return [](int count) static { return count + 1; }; }
auto consume(int count) { return [count](this auto&&) { return count; }; }
`,
            },
            {
                rule: 'loop-accumulator',
                unit: 'loop-fold.cpp',
                source: `#include <array>
#include <vector>
auto total(const std::array<int, 3>& values) {
    auto result = 0;
    for (int value : values) { result += value; } // diagnostic
    return result;
}
auto collect(const std::array<int, 3>& values) {
    std::vector<int> doubled;
    for (int value : values) { doubled.push_back(2 * value); } // diagnostic
    return doubled;
}
auto reduce_to_limit(int count) {
    while (count > 4) { --count; }
    return count;
}
void fill(std::vector<int>& output, const std::array<int, 3>& values) {
    for (int value : values) { output.push_back(2 * value); }
}
`,
            },
            {
                rule: 'ambient-input',
                unit: 'clock.cpp',
                source: `#include <chrono>
auto library_now() { return std::chrono::steady_clock::now(); } // diagnostic
auto elapsed(std::chrono::steady_clock::time_point start, std::chrono::steady_clock::time_point finish) { return finish - start; }
extern "C" auto host_now() { return std::chrono::steady_clock::now(); }
int main() { return std::chrono::steady_clock::now().time_since_epoch().count() == 0; }
`,
            },
            {
                rule: 'library-output',
                unit: 'library-output.cpp',
                source: `#include <cstdio>
#include <iostream>
auto announce() { return std::puts("ready"); } // diagnostic
auto log(int value) -> void { std::clog << value; } // diagnostic
auto display() -> const char* { return "ready"; }
struct Output { auto puts(const char*) -> void; };
auto write(Output& target) -> void { target.puts("ready"); }
`,
            },
            {
                rule: 'library-output',
                unit: 'program-output.cpp',
                source: `#include <cstdio>
auto display() { return std::puts("ready"); }
int main() { return display() < 0; }
`,
            },
            {
                rule: 'stop-aware-thread',
                unit: 'thread-owner.cpp',
                source: `#include <chrono>
#include <thread>
auto run(std::thread& worker) -> void { worker.join(); } // diagnostic
auto detach(std::jthread& worker) -> void { worker.detach(); } // diagnostic
auto wait() -> void { std::this_thread::sleep_for(std::chrono::milliseconds{2}); } // diagnostic
auto managed(std::jthread& worker) -> void { worker.request_stop(); }
struct Operation { auto detach() -> void; };
auto drop(Operation& operation) -> void { operation.detach(); }
`,
            },
            {
                rule: 'atomic-order',
                unit: 'atomic-order.cpp',
                source: `#include <atomic>
auto current(const std::atomic<int>& value) { return value.load(); } // diagnostic
auto update(std::atomic<int>& value, int next) { value.store(next); } // diagnostic
auto increment(std::atomic<int>& value) { return ++value; } // diagnostic
auto acquire(const std::atomic<int>& value) { return value.load(std::memory_order_acquire); }
auto publish(std::atomic<int>& value, int next) { value.store(next, std::memory_order_release); }
auto borrowed(const std::atomic<int>& value) -> const std::atomic<int>& { return value; }
`,
            },
            {
                rule: 'runtime-binding',
                unit: 'symbol.cpp',
                source: `#include <${runtimeBinding.header}>
auto constant(${runtimeBinding.handle} bundle) { return ${runtimeBinding.lookup}(bundle, "entry"); } // diagnostic
auto named(${runtimeBinding.handle} bundle) {
    const char* name = "entry";
    return ${runtimeBinding.lookup}(bundle, name); // diagnostic
}
auto loaded(${runtimeBinding.handle} bundle, const char* name) { return ${runtimeBinding.lookup}(bundle, name); }
namespace extension { auto ${runtimeBinding.lookup}(${runtimeBinding.handle}, const char*) -> int; }
auto application(${runtimeBinding.handle} bundle) { return extension::${runtimeBinding.lookup}(bundle, "entry"); }
`,
            },
            {
                rule: 'c-export',
                unit: 'wire.hpp',
                source: `#include <cstdint>
extern "C" {
    void close_wire(); // diagnostic
    auto fixed(unsigned long offset) noexcept -> void; // diagnostic
    auto read(int* value) noexcept -> void; // diagnostic
    auto safe(std::uint64_t offset, int* _Nonnull value) noexcept -> void;
    auto label(const char* _Nullable name) noexcept -> void;
}
`,
            },
            {
                rule: 'attribute-ban',
                unit: 'attributes.cpp',
                source: `[[nodiscard]] auto count() -> int; // diagnostic
[[deprecated]] auto legacy() -> void; // diagnostic
[[gnu::always_inline]] auto inlined() -> int { return 1; } // diagnostic
auto prioritize(bool ready) {
    if (ready) [[likely]] { return 7; } // diagnostic
    return 4;
}
[[gnu::cold]] auto recover() -> void;
auto count_exact() -> int;
`,
            },
            {
                rule: 'try-boundary',
                unit: 'exception-boundary.cpp',
                source: `#include <functional>
auto load() -> int;
auto ad_hoc() -> int {
    try { return load(); } catch (...) { return 0; } // diagnostic
}
template<class F> auto boundary(F perform) -> int {
    try { return perform(); } catch (...) { return 0; }
}
template<std::invocable F> auto contain(F&& perform) -> int {
    try { return std::invoke(std::forward<F>(perform)); } catch (...) { return 0; }
}
template<std::invocable F> auto forward_directly(F&& perform) -> int {
    try { return std::forward<F>(perform)(); } catch (...) { return 0; }
}
template<std::invocable F> auto convert_result(F&& perform) -> double {
    try { return std::invoke_r<double>(std::move(perform)); } catch (...) { return 0; }
}
template<class T> auto wrong(T&& value) -> int {
    try { return value + 1; } catch (...) { return 0; } // diagnostic
}
auto handled() { return boundary([] { return load(); }) + contain(load) + forward_directly(load) + convert_result(load); }
`,
            },
            {
                rule: 'try-boundary',
                unit: 'exception-boundary.mm',
                source: `#import <Foundation/NSException.h>
#include <functional>
auto load() -> int;
auto ad_hoc() -> int {
    @try { return load(); } @catch (NSException* caught) { return 0; } // diagnostic
}
template<std::invocable F> auto contain(F&& perform) -> int {
    try {
        @try { return std::invoke(std::forward<F>(perform)); }
        @catch (NSException* caught) { return 0; }
    } catch (...) { return 0; }
}
auto handled() { return contain(load); }
`,
            },
            {
                rule: 'value-alias',
                unit: 'alias.cpp',
                source: `enum class Mode { leading, trailing };
constexpr Mode selected = Mode::leading; // diagnostic
constexpr Mode same = selected; // diagnostic
constexpr auto ordinal = static_cast<int>(same);
constexpr long widened = ordinal;
constexpr int stored = ordinal;
const int* address() { return &stored; }
inline constexpr auto exported = selected;

struct Record { int value; };
constexpr Record seed{3};
constexpr auto copied = seed;
constexpr auto value = seed.value;
constexpr int count = 8;
constexpr int repetitions = count; // diagnostic
auto read_count() -> int { return ((repetitions)); }
int f(int& raw, const int& immutable, Record& record) {
    auto& forwarded = raw; // diagnostic
    const auto& same_view = immutable; // diagnostic
    const auto& readonly_view = raw;
    auto snapshot = raw;
    auto& projection = record.value;
    auto& [projected] = record;
    return forwarded + same_view + readonly_view + snapshot + projection + projected;
}
`,
            },
            {
                rule: 'objc-error-order',
                unit: 'out-error.mm',
                source: `#import <Foundation/Foundation.h>
struct Outcome { Outcome(NSData*, NSError*); };
void use(Outcome);
void use(NSError*, NSData*, NSData*);
NSError* __autoreleasing* replacement(NSError* const*);
@interface Inspector : NSObject
- (NSData*)inspect:(NSError* const*)input;
- (NSData*)inspectValue:(NSError*)input;
@end
void read(NSURL* url, NSError* other, Inspector* inspector) {
    NSError* error = nil;
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:&error], error)); // diagnostic
    use(error, [NSData dataWithContentsOfURL:url options:0 error:&other], [NSData dataWithContentsOfURL:url options:0 error:&error]); // diagnostic
    use(Outcome{[NSData dataWithContentsOfURL:url options:0 error:&error], error});
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:&error], other));
    use(Outcome([inspector inspect:&error], error));
    use(Outcome([inspector inspectValue:*(&error)], error));
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:replacement(&error)], error));
    const auto data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    use(Outcome(data, error));
}
`,
            },
            {
                rule: 'sdk-enum-cast',
                unit: 'thermal-state.mm',
                source: `#import <Foundation/NSProcessInfo.h>
#include <algorithm>
#include <bit>
#include <cstdint>
#include <utility>
enum class Pressure : NSInteger { normal, active, constrained, critical };
enum class Internal : std::uint8_t { quiet, loud };
auto direct(NSProcessInfoThermalState state) { return static_cast<Pressure>(state); } // diagnostic
auto functional(NSProcessInfoThermalState state) { return Pressure(state); } // diagnostic
auto c_style(NSProcessInfoThermalState state) { return (Pressure)state; } // diagnostic
auto untyped(NSProcessInfoThermalState state) { return static_cast<Pressure>(static_cast<NSInteger>(state)); } // diagnostic
auto clamped(NSProcessInfo* process) {
    return static_cast<Pressure>(std::clamp<NSInteger>(process.thermalState, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical)); // diagnostic
}
auto clamped_ordinal(NSProcessInfoThermalState state) { return static_cast<Pressure>(std::clamp<NSInteger>(state, 0, 3)); } // diagnostic
auto converted(NSProcessInfoThermalState state) { return static_cast<Pressure>(std::to_underlying(state)); } // diagnostic
auto copied(NSProcessInfoThermalState state) { return std::bit_cast<Pressure>(state); } // diagnostic
auto copied_ordinal(NSProcessInfoThermalState state) { return std::bit_cast<Pressure>(std::to_underlying(state)); } // diagnostic
auto decode(NSInteger value) { return static_cast<Pressure>(value); }
auto wire(NSInteger value) { return std::bit_cast<Pressure>(value); }
auto clamp_wire(NSInteger value) { return static_cast<Pressure>(std::clamp<NSInteger>(value, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical)); }
auto bridge_bits(Internal value) { return static_cast<Pressure>(value); }
auto switch_state(NSProcessInfoThermalState state) { return static_cast<Pressure>(static_cast<bool>(state)); }
auto keep(NSProcessInfoThermalState value) { return static_cast<NSProcessInfoThermalState>(value); }
auto honest(NSProcessInfoThermalState state) {
    return state == NSProcessInfoThermalStateFair ? Pressure::active : Pressure::normal;
}
`,
            },
            {
                rule: 'dangling-member-projection',
                unit: 'projection.cpp',
                source: `#include <array>
#include <functional>
#include <ranges>
struct Row { int count; };
auto make(int count) -> Row { return {count}; }
auto keep(Row& row) -> Row& { return row; }
auto from_value() { return std::views::iota(0, 4) | std::views::transform(make) | std::views::transform(&Row::count); } // diagnostic
auto from_lambda() { return std::views::iota(0, 4) | std::views::transform([](int count) { return Row{count}; }) | std::views::transform(&Row::count); } // diagnostic
auto direct() { return std::views::transform(std::views::transform(std::views::iota(0, 4), make), &Row::count); } // diagnostic
auto from_reference(std::array<Row, 4>& rows) { return rows | std::views::transform(keep) | std::views::transform(&Row::count); }
auto from_wrapper(std::array<Row, 4>& rows) { return rows | std::views::transform([](Row& row) { return std::ref(row); }) | std::views::transform(&Row::count); }
auto projecting_value() { return std::views::iota(0, 4) | std::views::transform(make) | std::views::transform([](Row row) { return row.count; }); }
`,
            },
            {
                rule: 'hidden-condition',
                unit: 'hidden.cpp',
                source: `#include <algorithm>
#include <optional>
#include <ranges>
#include <span>
#include <vector>
struct Panel { std::vector<int> rows; };
auto redraw(Panel& panel) -> void;
auto lookup(const Panel& panel, int key) -> std::vector<int>;
auto find(Panel* panel) -> std::optional<int>;
auto price(int row) -> int;
constexpr auto show = [](const auto&) {};
auto gated(Panel& panel, bool due) -> void { std::ranges::for_each(due ? std::span{panel.rows} : std::span<int>{}, show); } // diagnostic
auto named(Panel& panel, bool due) -> void {
    const auto gate = due ? std::span{panel.rows} : std::span<int>{};
    std::ranges::for_each(gate, show); // diagnostic
}
auto sifted(const Panel& panel) -> void { std::ranges::for_each(std::views::single(panel.rows.size()) | std::views::filter([](auto size) { return size > 0; }), show); } // diagnostic
auto voided(int row, bool due) -> void { static_cast<void>(due && price(row) > 0); } // diagnostic
auto mapped(Panel& panel) -> void {
    const auto _ = find(&panel).transform([&](int row) { redraw(panel); return row; }); // diagnostic
}
auto cleared(Panel& panel, bool full) -> void { std::erase_if(panel.rows, [full](int) { return full; }); } // diagnostic
auto unread(Panel& panel, int floor) -> std::optional<int> { return find(&panel).transform([floor](int) { return price(floor); }); } // diagnostic
auto searched(const Panel& panel, int key) -> void { std::ranges::for_each(lookup(panel, key), show); }
auto either(const Panel& first, const Panel& second, bool due) -> void { std::ranges::for_each(due ? first.rows : second.rows, show); }
auto filtered(const Panel& panel) -> void { std::ranges::for_each(panel.rows | std::views::filter([](int row) { return row > 0; }), show); }
auto chosen(bool due) -> std::optional<int> { return due ? std::optional{1} : std::nullopt; }
auto read(Panel& panel) -> std::optional<int> { return find(&panel).transform([](int row) { return row + 1; }); }
`,
            },
            {
                rule: 'self-assignment',
                unit: 'assignment.cpp',
                source: `#include <optional>
#include <utility>
#include <vector>
struct Cache { std::optional<std::vector<int>> rows; int hits; auto refresh(bool same) -> void; };
auto build() -> std::optional<std::vector<int>>;
auto copied(Cache& cache, bool same) -> void { cache.rows = same ? cache.rows : build(); } // diagnostic
auto moved(Cache& cache, bool same) -> void { cache.rows = same ? std::move(cache.rows) : build(); } // diagnostic
auto Cache::refresh(bool same) -> void { rows = same ? rows : build(); } // diagnostic
auto taken(Cache& cache, Cache& next, bool same) -> void { cache.rows = same ? std::move(next.rows) : build(); }
auto scalar(Cache& cache, bool same) -> void { cache.hits = same ? cache.hits : 0; }
`,
            },
            {
                rule: 'enumerator-fallback',
                unit: 'dispatch.cpp',
                source: `#include <utility>
enum class Kind { one, two };
namespace magic_enum {
template <typename Visitor, typename Enum> auto enum_switch(Visitor&& visit, Enum) -> int { return visit(0); }
}
template <typename... Arms> struct Overloaded : Arms... { using Arms::operator()...; };
auto swallowed(Kind kind) -> int { return magic_enum::enum_switch(Overloaded{[](int value) { return value; }, [](auto) { return 1; }}, kind); } // diagnostic
auto uniform(Kind kind) -> int { return magic_enum::enum_switch([](auto value) { return static_cast<int>(value); }, kind); }
auto closed(Kind kind) -> int {
    switch (kind) {
        case Kind::one: return 1;
        case Kind::two: return 2;
    }
    std::unreachable();
}
`,
            },
            {
                rule: 'enum-chain',
                unit: 'chain.cpp',
                source: `enum class Kind { one, two, three };
auto chained(Kind kind) -> int { return kind == Kind::one ? 1 : kind == Kind::two ? 2 : 3; } // diagnostic
auto single(Kind kind) -> int { return kind == Kind::one ? 1 : 2; }
auto unrelated(Kind first, Kind second) -> int { return first == Kind::one ? 1 : second == Kind::two ? 2 : 3; }
`,
            },
            {
                rule: 'positional-table',
                unit: 'table.cpp',
                source: `#include <array>
#include <cstddef>
#include <utility>
enum class Kind { one, two };
struct Plain { int value; };
struct Row { Kind kind; int value; };
constexpr std::array values{1, 2};
constexpr std::array plain{Plain{1}, Plain{2}};
constexpr std::array rows{Row{Kind::one, 1}, Row{Kind::two, 2}};
auto scalar(Kind kind) -> int { return values[static_cast<std::size_t>(std::to_underlying(kind))]; } // diagnostic
auto record(Kind kind) -> int { return plain[static_cast<std::size_t>(kind)].value; } // diagnostic
auto named(Kind kind) -> int { return rows[static_cast<std::size_t>(kind)].value; }
auto indexed(std::size_t index) -> int { return values[index]; }
static_assert(values[static_cast<std::size_t>(Kind::two)] == 2);
`,
            },
            {
                rule: 'impure-step',
                unit: 'step.cpp',
                source: `#include <algorithm>
#include <ranges>
#include <vector>
struct Meter { int seen; std::vector<int> rows; };
auto viewed(Meter& meter) { return meter.rows | std::views::transform([&meter](int row) { meter.seen += row; return meter.seen; }); } // diagnostic
auto tested(const std::vector<int>& rows, std::vector<int>& kept) -> bool { return std::ranges::any_of(rows, [&kept](int row) { kept.push_back(row); return row > 0; }); } // diagnostic
auto folded(Meter& meter) -> int { return std::ranges::fold_left(meter.rows, 0, [&meter](int sum, int row) { ++meter.seen; return sum + row; }); } // diagnostic
auto local(const std::vector<int>& rows, int floor) { return rows | std::views::transform([floor](int row) { int raised = row; raised += floor; return raised; }); }
auto accumulated(const std::vector<int>& rows) { return std::ranges::fold_left(rows, std::vector<int>{}, [](std::vector<int> held, int row) { held.push_back(row); return held; }); }
auto visited(Meter& meter) -> void { std::ranges::for_each(meter.rows, [&meter](int row) { meter.seen += row; }); }
`,
            },
            {
                rule: 'named-discard',
                unit: 'discard.cpp',
                source: `#include <algorithm>
#include <expected>
#include <vector>
auto save(int row) -> std::expected<void, int>;
auto show(int row) -> void;
auto hidden(int row) -> void {
    const auto _ = save(row); // diagnostic
}
auto arm(int row, bool due) -> void { due ? static_cast<void>(save(row)) : show(row); } // diagnostic
auto folded(const std::vector<int>& rows) -> void { static_cast<void>(std::ranges::fold_left(rows, 0, [](int sum, int row) { return sum + row; })); } // diagnostic
auto returned(int row) -> std::expected<void, int> { return save(row); }
auto handled(int row) -> void {
    const auto saved = save(row);
    show(saved ? row : saved.error());
}
auto inserted(std::vector<int>& rows) -> void { const auto _ = rows.emplace_back(1); }
`,
            },
            {
                rule: 'copying-move',
                unit: 'move.cpp',
                source: `#include <string>
#include <utility>
struct Legacy {
    Legacy();
    Legacy(const Legacy& other);
    auto operator=(const Legacy& other) -> Legacy&;
};
auto take(Legacy value) -> void;
auto copied(Legacy value) -> void { take(std::move(value)); } // diagnostic
auto store(std::string value) -> void;
auto moved(std::string value) -> void { store(std::move(value)); }
`,
            },
            {
                rule: 'comma-statement',
                unit: 'comma.cpp',
                source: `#include <cstdlib>
struct List { int seen; };
auto redraw(List& list) -> void;
auto hidden(List& list) -> int { return (redraw(list), list.seen); } // diagnostic
auto refused(bool valid, int value) -> int { return valid ? value : (std::abort(), value); }
template <typename... Values> auto every(Values&... values) -> void { (redraw(values), ...); }
auto both(List& first, List& second) -> void { every(first, second); }
`,
            },
            {
                rule: 'class-name-test',
                unit: 'class.mm',
                source: `#import <Foundation/Foundation.h>
#include <cstring>
#include <objc/runtime.h>
auto spelled(id object) -> bool { return std::strcmp(class_getName([object class]), "Canvas") == 0; } // diagnostic
auto named(id object) -> bool { return [NSStringFromClass([object class]) isEqualToString:@"Canvas"]; } // diagnostic
auto tested(id object) -> bool { return [object isKindOfClass:[NSString class]]; }
auto printed(id object) -> NSString* { return NSStringFromClass([object class]); }
`,
            },
            {
                rule: 'variadic-implementation',
                unit: 'implementation.mm',
                source: `#import <Foundation/Foundation.h>
#include <objc/runtime.h>
auto variadic(id object, SEL selector, ...) -> void;
auto declared(id object, SEL selector) -> void;
auto wrong(Class type, SEL selector) -> void { class_addMethod(type, selector, (IMP)variadic, "v@:"); } // diagnostic
auto right(Class type, SEL selector) -> void { class_addMethod(type, selector, (IMP)declared, "v@:"); }
`,
            },
            {
                rule: 'presence-filter',
                unit: 'presence.cpp',
                source: `#include <optional>
#include <ranges>
#include <vector>
auto parse(int row) -> std::optional<int>;
auto twice(const std::vector<int>& rows) { return rows | std::views::transform(parse) | std::views::filter([](const std::optional<int>& row) { return row.has_value(); }); } // diagnostic
auto valued(const std::vector<int>& rows) { return rows | std::views::transform([](int row) { return row + 1; }) | std::views::filter([](int row) { return row > 0; }); }
auto held(const std::vector<std::optional<int>>& rows) { return rows | std::views::filter([](const std::optional<int>& row) { return row.has_value(); }); }
`,
            },
            {
                rule: 'eager-fallback',
                unit: 'fallback.cpp',
                source: `#include <optional>
#include <string>
#include <utility>
#include <vector>
auto build() -> std::vector<int>;
auto joined(std::optional<std::string> value, const std::string& stem) -> std::string { return value.value_or(stem + "x"); } // diagnostic
auto built(std::optional<std::vector<int>> value) -> std::vector<int> { return value.value_or(build()); } // diagnostic
auto empty(std::optional<std::string> value) -> std::string { return value.value_or(std::string{}); }
auto given(std::optional<std::vector<int>> value, std::vector<int> other) -> std::vector<int> { return value.value_or(std::move(other)); }
`,
            },
            {
                rule: 'tested-optional',
                unit: 'optional.cpp',
                source: `#include <optional>
auto tested(std::optional<int> value) -> std::optional<int> { return value ? std::optional{*value + 1} : std::nullopt; } // diagnostic
auto mapped(std::optional<int> value) -> std::optional<int> { return value.transform([](int held) { return held + 1; }); }
auto folded(std::optional<int> value) -> int { return value ? *value : 0; }
`,
            },
        ].filter(({ unit }) => !unit.endsWith('.mm') || process.platform === 'darwin'),
    )('reports the $rule violations in $unit', ({ rule, unit, source }, { workspace }) => {
        const sdk = unit.endsWith('.mm') ? ['-fobjc-arc', '-isysroot', execFileSync(...workspace.spawned('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf-8' })).trim()] : [];
        const config = fileURLToPath(new URL('../../../../../.clang-tidy', import.meta.url));
        const result = spawnSync(...workspace.write({ [unit]: source }).spawned('clang-tidy', ['--experimental-custom-checks', `--config-file=${config}`, `--checks=-*,custom-${rule}`, unit, '--', '-std=c++26', ...sdk], { encoding: 'utf-8' }));
        const check = `custom-${rule},-warnings-as-errors`;
        const expected = source.split('\n').flatMap((line, index) => (line.endsWith('// diagnostic') ? [{ line: String(index + 1), check }] : []));
        const findings = [...result.stdout.matchAll(/^.+?:(?<line>\d+):\d+: error: .+ \[(?<check>[^\]]+)\]$/gmu)].map(({ groups }) => ({ line: groups?.['line'], check: groups?.['check'] }));

        expect({ status: result.status, findings }, `${result.stdout}${result.stderr}`).toStrictEqual({ status: expected.length === 0 ? 0 : 1, findings: expected });
    });
});

describe('authored native aliases', () => {
    it.for([
        {
            unit: 'calls.cpp',
            source: `namespace sdk { struct Size {}; }
namespace short_name = sdk; // no-type-alias-cpp
template<class T> using Forwarded = T; // no-type-alias-cpp
struct Unused { using value_type = int; }; // no-type-alias-cpp
struct Cursor {
    using value_type = int;
    int& operator*();
    Cursor& operator++();
};
using sdk::Size;
typedef sdk::Size Extent; // no-redundant-native-typedef
typedef struct { int payload; } Created;
typedef struct Opaque Opaque;
#define RELAY sdk::Size // no-type-alias-cpp
#define DEFINE_ALIAS(Name) using Name = sdk::Size // no-type-alias-cpp
#define FEATURE_GROUP (1 << 2)
`,
        },
        {
            unit: 'classes.m',
            source: `#import <Foundation/NSObject.h>
@compatibility_alias NewName NSObject; // no-type-alias-cpp
typedef NSObject* Reference; // no-redundant-native-typedef
`,
        },
        {
            unit: 'lookup.metal',
            source: `#include <metal_stdlib>
using Pixel = metal::float4; // no-type-alias-cpp
typedef metal::float4 Texel; // no-redundant-native-typedef
`,
        },
        {
            unit: 'wire.h',
            source: `#include <stdint.h>
typedef uint32_t NativeOrdinal;
typedef struct SignedRecord { NativeOrdinal ordinal; } SignedRecord;
typedef void (*Received)(const SignedRecord*);
`,
        },
    ])('distinguishes redundant names from their contracts in $unit', ({ unit, source }, { workspace }) => {
        const config = fileURLToPath(new URL('../../../../../sgconfig.yml', import.meta.url));
        const rule = fileURLToPath(new URL('../../../../../tools/ast-grep/rules/cpp/syntax/no-type-alias-cpp.yml', import.meta.url));
        const read = Schema.decodeSync(Schema.fromJsonString(Schema.Array(Schema.Struct({ ruleId: Schema.String, range: Schema.Struct({ start: Schema.Struct({ line: Schema.Int }) }) }))));
        const result = spawnSync(...workspace.write({ [unit]: source }).spawned('ast-grep', ['scan', '--config', config, '--rule', rule, '--json=compact', unit], { encoding: 'utf-8' }));
        const expected = source.split('\n').flatMap((line, index) => {
            const ruleId = /\/\/ (?<ruleId>no-[\w-]+)$/u.exec(line)?.groups?.['ruleId'];
            return ruleId === undefined ? [] : [`${index}:${ruleId}`];
        });
        const findings = read(result.stdout).map(({ range, ruleId }) => `${range.start.line}:${ruleId}`);

        expect([result.status, findings.toSorted()]).toStrictEqual([expected.length === 0 ? 0 : 1, expected.toSorted()]);
    });
});

describe('clang-tidy targets', () => {
    it.for([
        { case: 'sets a clang-tidy launcher without export fixes dir', cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' }, expected: [false, true, false] },
        { case: 'sets a clang-tidy launcher with export fixes dir', cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy', CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/default/fixes' }, expected: [false, false, true] },
        { case: 'sets no clang-tidy launcher', cacheVariables: {}, expected: [true, false, false] },
    ])('infers [build, check, fix] where the configure preset $case', async ({ cacheVariables, expected }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: cacheVariables }) }));

        const inferred = graph.nodes['fixture_core']?.data.targets ?? {};

        expect(['build' in inferred, 'check' in inferred, 'fix' in inferred]).toStrictEqual(expected);
    });

    it.for([
        { case: 'file its --config-file names via ${sourceDir}', launcher: 'clang-tidy;--config-file=${sourceDir}/tools/tidy.yaml', files: ['{workspaceRoot}/tools/tidy.yaml'] },
        { case: 'relative --config-file path resolved against build folder', launcher: 'clang-tidy;--config-file=../../tools/tidy.yaml', files: ['{workspaceRoot}/tools/tidy.yaml'] },
        { case: 'each .clang-tidy above or inside project folder', launcher: 'clang-tidy', files: ['{workspaceRoot}/.clang-tidy', '{workspaceRoot}/libs/.clang-tidy', '{workspaceRoot}/libs/core/**/.clang-tidy'] },
    ])('hashes in check $case', async ({ launcher, files }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_CXX_CLANG_TIDY: launcher } }) }));

        const { inputs = [] } = graph.nodes['fixture_core']?.data.targets?.['check'] ?? {};

        expect(
            inputs
                .filter(Predicate.isString)
                .filter((input) => input.endsWith('tidy.yaml') || input.endsWith('.clang-tidy'))
                .toSorted(),
        ).toStrictEqual(files);
    });

    it('fix rewrites the project source from the fix preset export dir without removing change description files or mutating lint', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...tree,
                'CMakePresets.json': presets({
                    lint: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=*' },
                    fix: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=-*', CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' },
                }),
            }),
        );

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'fix' });
        const fixesDir = join(workspace.root, 'build/fix/fixes');

        expect([success, readFileSync(join(workspace.root, 'libs/core/core.cpp'), 'utf-8'), readFileSync(join(workspace.root, 'build/lint/CMakeCache.txt'), 'utf-8').includes('EXPORT_FIXES_DIR'), existsSync(fixesDir) && readdirSync(fixesDir, { recursive: true }).length > 0]).toStrictEqual([
            true,
            'int *none() { return nullptr; }\n',
            false,
            true,
        ]);
    });

    it('fix applies the fixes of a language whose launcher and export dir the preset gains after the graph was read', async ({ workspace }) => {
        const launcher = 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=-*';
        const graph = await configuredGraph(
            workspace.write({
                ...tree,
                'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES C CXX)\nadd_library(fixture_core STATIC core.cpp none.c)\n',
                'libs/core/none.c': 'int *none(void) { return 0; }\n',
                'CMakePresets.json': presets({ fix: { CMAKE_CXX_CLANG_TIDY: launcher, CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' } }),
            }),
        );
        workspace.write({
            'CMakePresets.json': presets({
                fix: {
                    CMAKE_CXX_CLANG_TIDY: launcher,
                    CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes',
                    CMAKE_C_CLANG_TIDY: `${launcher};--extra-arg=-std=c23`,
                    CMAKE_C_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes-c',
                },
            }),
        });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'fix' });

        expect([success, readFileSync(join(workspace.root, 'libs/core/none.c'), 'utf-8')]).toStrictEqual([true, 'int *none(void) { return nullptr; }\n']);
    });
});
