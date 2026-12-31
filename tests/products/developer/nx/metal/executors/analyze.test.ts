import { globSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import metal from '@rasm/nx-metal';
import { analyzeExecutor } from '@rasm/nx-metal/executors/analyze/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const DRIVER = fileURLToPath(import.meta.resolve('@rasm/compilation/metal/compile'));
const RECURSIVE = 'static int depth(device const int* tree, int node) { return node < 0 ? 0 : 1 + depth(tree, tree[node]) + depth(tree, tree[node + 1]); }\n[[kernel]] void walk(device const int* tree [[buffer(0)]], device int* output [[buffer(1)]]) { output[0] = depth(tree, 0); }\n';
const SURFACE_192 = 'struct Surface { float4 a; float3 b; float4 rows[10]; };';
const SURFACE_208 = 'struct Surface { float4 a; float3 b; float c; float4 rows[10]; };';

const kernel = (name: string, input: string, body: string, output = input) => `[[kernel]] void ${name}(const device ${input}* input [[buffer(0)]], device ${output}* output [[buffer(1)]], uint at [[thread_position_in_grid]]) { ${body} }`;
const shader = (name: string, ...declarations: readonly string[]) => ({ [`shaders/${name}.metal`]: `#include <metal_stdlib>\n${declarations.join('\n')}\n` });
const shared = (value: string, ...readers: readonly string[]) => ({ 'shaders/shared.h': `static inline float shared() { return ${value}; }\n`, ...Struct.Record(readers, '#include "shared.h"\n') });

const native = (files: Record.ReadonlyRecord<string, string>, command = 'metal --config .config/metal.cfg -mllvm -inline-threshold=1000000') => ({
    ...files,
    'CMakePresets.json': Formatter.formatJson({ version: 10, configurePresets: [{ name: 'shaders', generator: 'Ninja', binaryDir: '${sourceDir}' }] }),
    'build.ninja': [`rule CUSTOM_COMMAND\n  command = ${command}`, ...Record.keys(files).map((unit) => `build ${unit}.air: CUSTOM_COMMAND ${unit}`), ''].join('\n'),
});

const LARGE_PARAM = shader(
    'large_param',
    SURFACE_192,
    '[[gnu::noinline]] static float score(const Surface state) { float total = state.a.x + state.b.z; for (uint i = 0U; i < 10U; ++i) { total += metal::dot(state.rows[i], float4(1.0F)); } return total; }',
    kernel('measure', 'Surface', 'const Surface one = input[at]; const Surface two = input[at + 1U]; output[at] = score(one) + score(two);', 'float'),
);

const OUT_OF_LINE_NATURAL = shader(
    'unlined',
    SURFACE_192,
    `static Surface refine(Surface state, float gain) {
    for (uint i = 0U; i < 10U; ++i) {
        const float4 s = metal::sin(state.rows[i] * gain + state.a);
        const float4 t = metal::cos(state.rows[i] - float4(state.b, 1.0F));
        state.rows[i] = metal::fma(s, t, metal::exp(metal::clamp(s - t, -2.0F, 2.0F)));
    }
    state.a = metal::sin(state.a + state.rows[0] + state.rows[9]);
    state.b = metal::cos(state.b + state.rows[4].xyz);
    return state;
}`,
    kernel('pass_one', 'Surface', 'const Surface step = refine(input[at], 1.25F); output[at] = refine(step, 0.75F);'),
    kernel('pass_two', 'Surface', 'const Surface step = refine(input[at], 2.5F); output[at] = refine(step, 0.5F);'),
);

const SHARED = shared('1.0F', 'shaders/reader.metal');

const it = Workspace.it
    .extend('store', ({ workspace }) => join(workspace.root, '.cache', 'store'))
    .extend('analyzing', ({ workspace, store }) => {
        workspace
            .install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json'))
            .write({
                'package.json': Formatter.formatJson({ name: 'shaders' }),
                '.config/metal.cfg': '-ffp-contract=off\n',
                'textures/module.modulemap': 'module textures { header "textures.h" export * }\n',
                'textures/textures.h': '#pragma once\n#include <metal_stdlib>\n',
                ...shader('kernel', '[[kernel]] void fill(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = 1.0F; }'),
            });
        vi.stubEnv('XDG_CACHE_HOME', store);
        return async (files: Record.ReadonlyRecord<string, string> = {}, ...paths: readonly string[]) => {
            const graph = await workspace.write(files).graph(metal, { checks: ['shaders/**/*.metal'], textures: 'textures', ...('CMakePresets.json' in files && { cmakePreset: 'shaders' }) });
            const { success, result } = await workspace.execute(analyzeExecutor, { graph, project: 'shaders', target: 'check--metal' }, { __unparsed__: paths });
            return { success, printed: result.terminalOutput };
        };
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('analyze executor', () => {
    it('passes valid shaders and writes no diagnostic', async ({ analyzing }) => {
        await expect(analyzing()).resolves.toStrictEqual({ success: true, printed: 'Shaders 1/1, header contexts 0. Compiled 1, unchanged 0, refused 0\n' });
    });

    it('reuses the group options when the Ninja command targets a different output', async ({ analyzing }) => {
        const empty = { 'shaders/kernel.metal': '#include <metal_stdlib>\n' };
        await analyzing(empty);

        const { success, printed } = await analyzing(native(empty, `node "${DRIVER}" toolchain . textures $in other.air --config missing.cfg`));

        expect(success).toBe(true);
        expect(printed).toContain('Compiled 0, unchanged 1');
    });

    it.for([
        { case: 'the shader at a path', path: 'shaders/reader.metal', shaders: 1, headers: 0 },
        { case: 'a header and the shaders that include it', path: 'shaders/shared.h', shaders: 1, headers: 1 },
        { case: 'every shader below a folder', path: 'shaders', shaders: 2, headers: 0 },
    ])('selects $case', async ({ path, shaders, headers }, { analyzing }) => {
        const { success, printed } = await analyzing(SHARED, path);

        expect(success).toBe(true);
        expect(printed).toContain(`Shaders ${shaders}/2, header contexts ${headers}`);
    });

    it('refuses a path no shader is at or includes', async ({ analyzing }) => {
        await expect(analyzing({ 'shaders/unread.h': '' }, 'shaders/unread.h')).rejects.toSatisfy(matchError(/no shader of shaders is there or includes a file there/v));
    });

    it('compiles again only the shaders that include an edited header', async ({ analyzing }) => {
        await analyzing(SHARED);

        const { printed } = await analyzing(shared('2.0F'));

        expect(printed).toContain('Shaders 2/2, header contexts 0. Compiled 1, unchanged 1');
    });

    it('shares a concurrent compile and reuses the original shader after an edit', async ({ analyzing, store, workspace }) => {
        const cached = () => new Set(globSync(['*/blobs/*', '**/*.json'], { cwd: store }).map((file) => statSync(join(store, file), { bigint: true }).ino));
        const runs = await Promise.all([analyzing(), analyzing()]);
        const original = cached();

        expect(runs.every(Struct.get('success'))).toBe(true);
        expect(runs.filter(({ printed }) => printed.includes('Compiled 1'))).toHaveLength(1);

        const edited = await workspace.withEdit('shaders/kernel.metal', RECURSIVE, analyzing);
        const revisions = cached();

        expect(edited.success).toBe(false);
        expect(revisions.isSupersetOf(original)).toBe(true);
        expect(revisions.size).toBeGreaterThan(original.size);

        await expect(analyzing()).resolves.toMatchObject({ success: true });
        expect(cached()).toStrictEqual(revisions);
    });

    it.for([
        { case: 'an inlined helper passing and returning a large struct by value', files: shader('inlined', SURFACE_208, 'static inline Surface shift(Surface state, float delta) { state.a += delta; state.rows[0] += delta; return state; }', kernel('apply', 'Surface', 'output[at] = shift(input[at], 1.0F);')) },
        {
            case: 'an out-of-line helper passing large structs by thread reference',
            files: shader(
                'reference',
                SURFACE_208,
                '[[gnu::noinline]] static void transform(const thread Surface& source, thread Surface& target) { target = source; for (uint i = 0U; i < 10U; ++i) { target.rows[i] += source.a; } }',
                kernel('apply', 'Surface', 'const Surface a = input[at]; Surface b; Surface c; transform(a, b); transform(b, c); output[at] = c;'),
            ),
        },
        {
            case: 'an out-of-line helper at the 128-byte project limit and with vectors',
            files: shader(
                'small',
                'struct Compact { float4 rows[8]; };',
                '[[gnu::noinline]] static Compact twist(Compact state) { for (uint i = 0U; i < 8U; ++i) { state.rows[i] = metal::sin(state.rows[i]); } return state; }',
                '[[gnu::noinline]] static float4 mix_vec(float4 a, float4 b, float t) { return metal::mix(a, b, t); }',
                kernel('run', 'Compact', 'Compact a = twist(input[at]); a.rows[0] = mix_vec(a.rows[0], a.rows[1], 0.5F); output[at] = twist(a);'),
            ),
        },
        {
            case: 'a shader entry point returning a large stage-out struct',
            files: shader(
                'entry',
                'struct StageOut { float4 position [[position]]; float4 a0; float4 a1; float4 a2; float4 a3; float4 a4; float4 a5; float4 a6; float4 a7; float4 a8; };',
                '[[vertex]] StageOut draw(uint id [[vertex_id]]) { const float4 value = float4(float(id)); return { value, value, value, value, value, value, value, value, value, value }; }',
            ),
        },
        { case: 'a large helper inlined when Metal raises the inline threshold directly', files: native(OUT_OF_LINE_NATURAL) },
        { case: 'a large helper inlined through the CMake driver with literal and empty includes', files: native(OUT_OF_LINE_NATURAL, `echo --config missing.cfg && node "${DRIVER}" "test compiler" . textures $in $out -DDEBUG --config .config/metal.cfg -I '&&' -I "" -mllvm -inline-threshold=1000000 && echo done`) },
    ])('passes $case', async ({ files }, { analyzing }) => {
        await expect(analyzing(files)).resolves.toMatchObject({ success: true });
    });

    it.for([
        { case: 'a large noinline helper when the Ninja command raises the inline threshold', files: native(LARGE_PARAM), diagnostic: /shaders\/large_param\.metal:3:1: error: out-of-line call passes 192 bytes by value[^\n]*128-byte project limit/v },
        { case: 'a shader that does not compile', files: { 'shaders/broken.metal': '[[kernel]] void broken(device float* output [[buffer(0)]]) { output[0] = undeclared; }\n' }, diagnostic: /shaders\/broken\.metal:1:\d+: error: use of undeclared identifier 'undeclared'/v },
        { case: 'a recursion the compiler keeps', files: { 'shaders/recursive.metal': RECURSIVE }, diagnostic: /shaders\/recursive\.metal:1:1: error: recursion survives compilation/v },
        { case: 'an out-of-line helper taking a large struct by value', files: LARGE_PARAM, diagnostic: /shaders\/large_param\.metal:3:1: error: out-of-line call passes 192 bytes by value[^\n]*const thread T&[^\n]*thread T&[^\n]*inline/v },
        {
            case: 'an out-of-line helper returning a large struct by value',
            files: shader(
                'large_return',
                SURFACE_208,
                '[[gnu::noinline]] static Surface build(const device Surface* source, uint at) { Surface out = source[at]; for (uint i = 0U; i < 10U; ++i) { out.rows[i] += float4(float(at + i)); } return out; }',
                kernel('emit', 'Surface', 'const Surface one = build(input, at); const Surface two = build(input, at + 1U); output[at] = at % 2U == 0U ? one : two;'),
            ),
            diagnostic: /shaders\/large_return\.metal:3:1: error: out-of-line call returns 208 bytes by value[^\n]*thread T&[^\n]*inline/v,
        },
        {
            case: 'an out-of-line helper taking flattened structs past 128 bytes',
            files: shader(
                'flattened',
                'struct Half { float4 a; float4 b; float4 c; float4 d; float4 e; };',
                '[[gnu::noinline]] static float blend(const Half left, const Half right) { return metal::dot(left.a + left.b + left.c + left.d + left.e, right.a + right.b + right.c + right.d + right.e); }',
                kernel('combine', 'Half', 'output[at] = blend(input[at], input[at + 1U]) + blend(input[at + 1U], input[at]);', 'float'),
            ),
            diagnostic: /shaders\/flattened\.metal:3:1: error: out-of-line call passes 160 bytes by value[^\n]*const thread T&[^\n]*thread T&[^\n]*inline/v,
        },
        { case: 'a helper the compiler leaves out of line with a large struct by value', files: OUT_OF_LINE_NATURAL, diagnostic: /shaders\/unlined\.metal:3:1: error: out-of-line call passes 196 bytes and returns 192 bytes by value[^\n]*const thread T&[^\n]*thread T&[^\n]*inline/v },
        { case: 'every shader a broken header stops, stating its fault once', files: shared('undeclared', 'shaders/first.metal', 'shaders/second.metal'), diagnostic: /^shaders\/shared\.h:1:\d+: error: [^\n]*'undeclared'\n(?:[^\n]*\n){2}stops 2 files\nShaders 3\/3, header contexts 0/v },
    ])('refuses $case', async ({ files, diagnostic }, { analyzing }) => {
        const { success, printed } = await analyzing(files);

        expect(success).toBe(false);
        expect(printed).toMatch(diagnostic);
    });
});
