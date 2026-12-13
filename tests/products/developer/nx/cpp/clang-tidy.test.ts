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
