import { globSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import metal from '@rasm/nx-metal';
import { analyzeExecutor } from '@rasm/nx-metal/executors/analyze/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const BROKEN = '[[kernel]] void broken(device float* output [[buffer(0)]]) { output[0] = undeclared; }\n';
const RECURSIVE = 'static int depth(device const int* tree, int node) { return node < 0 ? 0 : 1 + depth(tree, tree[node]) + depth(tree, tree[node + 1]); }\n[[kernel]] void walk(device const int* tree [[buffer(0)]], device int* output [[buffer(1)]]) { output[0] = depth(tree, 0); }\n';
const LARGE_PARAM = `#include <metal_stdlib>
struct Surface { float4 a; float3 b; float4 rows[10]; };
[[gnu::noinline]] static float score(const Surface state) {
    float total = state.a.x + state.b.z;
    for (uint i = 0U; i < 10U; ++i) { total += metal::dot(state.rows[i], float4(1.0F)); }
    return total;
}
[[kernel]] void measure(const device Surface* input [[buffer(0)]], device float* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    const Surface one = input[at];
    const Surface two = input[at + 1U];
    output[at] = score(one) + score(two);
}
`;
const LARGE_RETURN = `#include <metal_stdlib>
struct Surface { float4 a; float3 b; float c; float4 rows[10]; };
[[gnu::noinline]] static Surface build(const device Surface* source, uint at) {
    Surface out = source[at];
    for (uint i = 0U; i < 10U; ++i) { out.rows[i] += float4(float(at + i)); }
    return out;
}
[[kernel]] void emit(const device Surface* input [[buffer(0)]], device Surface* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    const Surface one = build(input, at);
    const Surface two = build(input, at + 1U);
    output[at] = at % 2U == 0U ? one : two;
}
`;
const FLATTENED_PARAMS = `#include <metal_stdlib>
struct Half { float4 a; float4 b; float4 c; float4 d; float4 e; };
[[gnu::noinline]] static float blend(const Half left, const Half right) {
    return metal::dot(left.a + left.b + left.c + left.d + left.e, right.a + right.b + right.c + right.d + right.e);
}
[[kernel]] void combine(const device Half* input [[buffer(0)]], device float* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    output[at] = blend(input[at], input[at + 1U]) + blend(input[at + 1U], input[at]);
}
`;
const OUT_OF_LINE_NATURAL = `#include <metal_stdlib>
struct Surface { float4 a; float3 b; float4 rows[10]; };
static Surface refine(Surface state, float gain) {
    for (uint i = 0U; i < 10U; ++i) {
        const float4 s = metal::sin(state.rows[i] * gain + state.a);
        const float4 t = metal::cos(state.rows[i] - float4(state.b, 1.0F));
        state.rows[i] = metal::fma(s, t, metal::exp(metal::clamp(s - t, -2.0F, 2.0F)));
    }
    state.a = metal::sin(state.a + state.rows[0] + state.rows[9]);
    state.b = metal::cos(state.b + state.rows[4].xyz);
    return state;
}
[[kernel]] void pass_one(const device Surface* input [[buffer(0)]], device Surface* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    const Surface step = refine(input[at], 1.25F);
    output[at] = refine(step, 0.75F);
}
[[kernel]] void pass_two(const device Surface* input [[buffer(0)]], device Surface* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    const Surface step = refine(input[at], 2.5F);
    output[at] = refine(step, 0.5F);
}
`;
const INLINED_LARGE = `#include <metal_stdlib>
struct Surface { float4 a; float3 b; float c; float4 rows[10]; };
static inline Surface shift(Surface state, float delta) {
    state.a += delta;
    state.rows[0] += delta;
    return state;
}
[[kernel]] void apply(const device Surface* input [[buffer(0)]], device Surface* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    output[at] = shift(input[at], 1.0F);
}
`;
const REFERENCE_LARGE = `#include <metal_stdlib>
struct Surface { float4 a; float3 b; float c; float4 rows[10]; };
[[gnu::noinline]] static void transform(const thread Surface& source, thread Surface& target) {
    target = source;
    for (uint i = 0U; i < 10U; ++i) { target.rows[i] += source.a; }
}
[[kernel]] void apply(const device Surface* input [[buffer(0)]], device Surface* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    const Surface a = input[at];
    Surface b;
    Surface c;
    transform(a, b);
    transform(b, c);
    output[at] = c;
}
`;
const SMALL_BOUND = `#include <metal_stdlib>
struct Compact { float4 rows[8]; };
[[gnu::noinline]] static Compact twist(Compact state) {
    for (uint i = 0U; i < 8U; ++i) { state.rows[i] = metal::sin(state.rows[i]); }
    return state;
}
[[gnu::noinline]] static float4 mix_vec(float4 a, float4 b, float t) { return metal::mix(a, b, t); }
[[kernel]] void run(const device Compact* input [[buffer(0)]], device Compact* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    Compact a = twist(input[at]);
    a.rows[0] = mix_vec(a.rows[0], a.rows[1], 0.5F);
    output[at] = twist(a);
}
`;
const ENTRY_LARGE = `#include <metal_stdlib>
struct StageOut { float4 position [[position]]; float4 a0; float4 a1; float4 a2; float4 a3; float4 a4; float4 a5; float4 a6; float4 a7; float4 a8; };
[[vertex]] StageOut draw(uint id [[vertex_id]]) {
    const float4 value = float4(float(id));
    return { value, value, value, value, value, value, value, value, value, value };
}
`;

const DRIVER = fileURLToPath(import.meta.resolve('@rasm/compilation/metal/compile'));
const native = (unit: string, source: string, command: string) => ({
    [unit]: source,
    'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'shaders', generator: 'Ninja', binaryDir: '${sourceDir}' }] }),
    'build.ninja': `rule CUSTOM_COMMAND
  command = ${command}
build ${unit}.air: CUSTOM_COMMAND ${unit}
`,
});
const raisedThreshold = (unit: string, source: string) => native(unit, source, 'metal --config .config/metal.cfg -mllvm -inline-threshold=1000000');

const swept = (rows: string, columns: string) => ({
    'shaders/swept.metal': `#include <metal_stdlib>
struct Record { uint count; uint inner; };
[[gnu::always_inline]] static inline float swept(uint count, float held) { for (uint index = 0U; index < count; ++index) { held = metal::sin(held + float(index)); } return held; }
[[kernel]] void swept_grid(constant Record& record [[buffer(0)]], device float* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    float held = float(at);
    for (uint row = 0U; row < ROWS; ++row) { held = swept(COLUMNS, held); }
    output[at] = held;
}
[[kernel]] void followed(const device uint* links [[buffer(0)]], device uint* output [[buffer(1)]], uint at [[thread_position_in_grid]]) {
    uint link = at;
    for (uint step = 0U; step < 64U && link != ~0U; ++step) { link = links[link]; }
    output[at] = link;
}
`
        .replace('ROWS', rows)
        .replace('COLUMNS', columns),
});

const it = Workspace.it
    .extend('store', ({ scratch }) => scratch('store-'))
    .extend('analyzing', ({ workspace, store }) => {
        workspace.install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json'));
        vi.stubEnv('XDG_CACHE_HOME', store);
        return async (files: Readonly<Record<string, string>>, ...paths: readonly string[]) => {
            const graph = await workspace
                .write({
                    'package.json': Formatter.formatJson({ name: 'shaders' }),
                    '.config/metal.cfg': '-ffp-contract=off\n',
                    'textures/module.modulemap': 'module textures { header "textures.h" export * }\n',
                    'textures/textures.h': '#pragma once\n#include <metal_stdlib>\n',
                    'shaders/kernel.metal': '#include <metal_stdlib>\n[[kernel]] void fill(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = 1.0F; }\n',
                    ...files,
                })
                .graph(metal, { checks: ['shaders/**/*.metal'], textures: 'textures', ...('CMakePresets.json' in files && { cmakePreset: 'shaders' }) });
            const { success, result } = await workspace.execute(analyzeExecutor, { graph, project: 'shaders', target: 'check--metal' }, { __unparsed__: paths });
            return { success, printed: result.terminalOutput };
        };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('analyze executor', () => {
    it('passes valid shaders and writes no diagnostic', async ({ analyzing }) => {
        const { success, printed } = await analyzing({});

        expect(success).toBe(true);
        expect(printed).toBe('Shaders 1/1, header contexts 0. Compiled 1, unchanged 0, refused 0\n');
    });

    it('reuses the group options when the Ninja command targets a different output', async ({ analyzing }) => {
        const unit = 'shaders/kernel.metal';
        const source = '#include <metal_stdlib>\n';
        const files = native(unit, source, `node "${DRIVER}" toolchain . textures $in other.air --config missing.cfg`);
        await analyzing({ [unit]: source });

        const { success, printed } = await analyzing(files);

        expect(success).toBe(true);
        expect(printed).toContain('Compiled 0, unchanged 1');
    });

    it.for([
        { case: 'the shader at a path', path: 'shaders/reader.metal', shaders: 1, headers: 0 },
        { case: 'a header and the shaders that include it', path: 'shaders/shared.h', shaders: 1, headers: 1 },
        { case: 'every shader below a folder', path: 'shaders', shaders: 2, headers: 0 },
    ])('selects $case', async ({ path, shaders, headers }, { analyzing }) => {
        const files = { 'shaders/shared.h': 'static inline float shared() { return 1.0F; }\n', 'shaders/reader.metal': '#include "shared.h"\n' };

        const { success, printed } = await analyzing(files, path);

        expect(success).toBe(true);
        expect(printed).toContain(`Shaders ${shaders}/2, header contexts ${headers}`);
    });

    it('refuses a path no shader is at or includes', async ({ analyzing }) => {
        await expect(analyzing({ 'shaders/unread.h': '' }, 'shaders/unread.h')).rejects.toSatisfy(matchError(/no shader of shaders is there or includes a file there/v));
    });

    it('compiles again only the shaders that include an edited header', async ({ analyzing }) => {
        const files = { 'shaders/shared.h': 'static inline float shared() { return 1.0F; }\n', 'shaders/reader.metal': '#include "shared.h"\n' };
        await analyzing(files);

        const { printed } = await analyzing({ 'shaders/shared.h': 'static inline float shared() { return 2.0F; }\n' });

        expect(printed).toContain('Shaders 2/2, header contexts 0. Compiled 1, unchanged 1');
    });

    it('shares a concurrent compile and reuses the original shader after an edit', async ({ analyzing, store }) => {
        const cached = () => new Set(globSync(['*/blobs/*', '**/*.json'], { cwd: store }).map((file) => statSync(join(store, file), { bigint: true }).ino));
        const runs = await Promise.all([analyzing({}), analyzing({})]);
        const original = cached();

        expect(runs.every(({ success }) => success)).toBe(true);
        expect(runs.filter(({ printed }) => printed.includes('Compiled 1'))).toHaveLength(1);

        const edited = await analyzing({ 'shaders/kernel.metal': RECURSIVE });
        const revisions = cached();

        expect(edited.success).toBe(false);
        expect(revisions.isSupersetOf(original)).toBe(true);
        expect(revisions.size).toBeGreaterThan(original.size);

        await expect(analyzing({})).resolves.toMatchObject({ success: true });
        expect(cached()).toStrictEqual(revisions);
    });

    it.for([
        { case: 'nested counts from memory that end at a constant', rows: 'metal::min(record.count, 64U)', columns: 'metal::min(metal::max(record.inner, 1U), 256U)' },
        { case: 'a count chosen between two constants', rows: '(record.count > 1U ? 8U : 4U)', columns: '4U' },
        { case: 'a count converted from a float before its limit', rows: 'metal::min(uint(as_type<float>(record.count)), 64U)', columns: '4U' },
    ])('passes $case, beside a walk that ends early', async ({ rows, columns }, { analyzing }) => {
        await expect(analyzing(swept(rows, columns))).resolves.toMatchObject({ success: true });
    });

    it.for([
        { case: 'an inlined helper passing and returning a large struct by value', files: { 'shaders/inlined.metal': INLINED_LARGE } },
        { case: 'an out-of-line helper passing large structs by thread reference', files: { 'shaders/reference.metal': REFERENCE_LARGE } },
        { case: 'an out-of-line helper at the 128-byte project limit and with vectors', files: { 'shaders/small.metal': SMALL_BOUND } },
        { case: 'a shader entry point returning a large stage-out struct', files: { 'shaders/entry.metal': ENTRY_LARGE } },
        { case: 'a large helper inlined when Metal raises the inline threshold directly', files: raisedThreshold('shaders/unlined.metal', OUT_OF_LINE_NATURAL) },
        {
            case: 'a large helper inlined through the CMake driver with literal and empty includes',
            files: native('shaders/unlined.metal', OUT_OF_LINE_NATURAL, `echo --config missing.cfg && node "${DRIVER}" "test compiler" . textures $in $out -strip-debug --config .config/metal.cfg -I '&&' -I "" -DDEBUG -mllvm -inline-threshold=1000000 && echo done`),
        },
    ])('passes $case', async ({ files }, { analyzing }) => {
        await expect(analyzing(files)).resolves.toMatchObject({ success: true });
    });

    it('still refuses a large noinline helper when the Ninja command raises the inline threshold', async ({ analyzing }) => {
        const { success, printed } = await analyzing(raisedThreshold('shaders/large_param.metal', LARGE_PARAM));

        expect(success).toBe(false);
        expect(printed).toMatch(/shaders\/large_param\.metal:3:1: error: out-of-line call passes 192 bytes by value[^\n]*128-byte project limit/v);
    });

    it.for([
        { case: 'a shader that does not compile', files: { 'shaders/broken.metal': BROKEN }, diagnostic: /shaders\/broken\.metal:1:\d+: error: use of undeclared identifier 'undeclared'/v },
        { case: 'a recursion the compiler keeps', files: { 'shaders/recursive.metal': RECURSIVE }, diagnostic: /shaders\/recursive\.metal:1:1: error: recursion survives compilation/v },
        { case: 'a loop whose count comes from memory', files: swept('record.count', '1U'), diagnostic: /shaders\/swept\.metal:6:1: error: one thread can run ∞ instructions/v },
        { case: 'nested loops with a small limit each and a product no command finishes', files: swept('metal::min(record.count, 16384U)', 'metal::min(record.inner, 16384U)'), diagnostic: /shaders\/swept\.metal:6:1: error: one thread can run \d[\d,]* instructions/v },
        { case: 'an out-of-line helper taking a large struct by value', files: { 'shaders/large_param.metal': LARGE_PARAM }, diagnostic: /shaders\/large_param\.metal:3:1: error: out-of-line call passes 192 bytes by value[^\n]*const thread T&[^\n]*thread T&[^\n]*inline/v },
        { case: 'an out-of-line helper returning a large struct by value', files: { 'shaders/large_return.metal': LARGE_RETURN }, diagnostic: /shaders\/large_return\.metal:3:1: error: out-of-line call returns 208 bytes by value[^\n]*thread T&[^\n]*inline/v },
        { case: 'an out-of-line helper taking flattened structs past 128 bytes', files: { 'shaders/flattened.metal': FLATTENED_PARAMS }, diagnostic: /shaders\/flattened\.metal:3:1: error: out-of-line call passes 160 bytes by value[^\n]*const thread T&[^\n]*thread T&[^\n]*inline/v },
        { case: 'a helper the compiler leaves out of line with a large struct by value', files: { 'shaders/unlined.metal': OUT_OF_LINE_NATURAL }, diagnostic: /shaders\/unlined\.metal:3:1: error: out-of-line call passes 196 bytes and returns 192 bytes by value[^\n]*const thread T&[^\n]*thread T&[^\n]*inline/v },
        {
            case: 'every shader a broken header stops, stating its fault once',
            files: { 'shaders/shared.h': 'static inline float shared() { return undeclared; }\n', 'shaders/first.metal': '#include "shared.h"\n', 'shaders/second.metal': '#include "shared.h"\n' },
            diagnostic: /^shaders\/shared\.h:1:\d+: error: [^\n]*'undeclared'\n(?:[^\n]*\n){2}stops 2 files\nShaders 3\/3, header contexts 0/v,
        },
    ])('refuses $case', async ({ files, diagnostic }, { analyzing }) => {
        const { success, printed } = await analyzing(files);

        expect(success).toBe(false);
        expect(printed).toMatch(diagnostic);
    });
});
