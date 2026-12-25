import { join } from 'node:path';
import metal from '@rasm/nx-metal';
import { analyze } from '@rasm/nx-metal/executors/analyze/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const BROKEN = '[[kernel]] void broken(device float* output [[buffer(0)]]) { output[0] = undeclared; }\n';
const RECURSIVE = 'static int depth(device const int* tree, int node) { return node < 0 ? 0 : 1 + depth(tree, tree[node]) + depth(tree, tree[node + 1]); }\n[[kernel]] void walk(device const int* tree [[buffer(0)]], device int* output [[buffer(1)]]) { output[0] = depth(tree, 0); }\n';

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

const it = Workspace.it.extend('analyzing', ({ workspace }) => {
    workspace.install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json'));
    vi.stubEnv('XDG_CACHE_HOME', join(workspace.root, 'store'));
    return async (files: Readonly<Record<string, string>>, ...paths: readonly string[]) => {
        const graph = await workspace
            .write({ 'package.json': Formatter.formatJson({ name: 'shaders' }), '.config/metal.cfg': '-ffp-contract=off\n', 'shaders/kernel.metal': '#include <metal_stdlib>\n[[kernel]] void fill(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = 1.0F; }\n', ...files })
            .graph(metal, { checks: ['shaders/**/*.metal'] });
        const { success, result } = await workspace.execute(analyze, { graph, project: 'shaders', target: 'check--metal' }, { __unparsed__: paths });
        return { success, printed: result.terminalOutput };
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('analyze executor', () => {
    it('passes valid shaders and writes no diagnostic', async ({ analyzing }) => {
        const { success, printed } = await analyzing({});

        expect(success).toBe(true);
        expect(printed).toMatch(/^1 of 1 shaders covered: 1 compiled, 0 unchanged, 0 refused\n$/v);
    });

    it.for([
        { case: 'the shader at a path', path: 'shaders/reader.metal', covered: 1 },
        { case: 'a header and the shaders that include it', path: 'shaders/shared.h', covered: 2 },
        { case: 'every shader below a folder', path: 'shaders', covered: 2 },
    ])('selects $case', async ({ path, covered }, { analyzing }) => {
        const files = { 'shaders/shared.h': 'static inline float shared() { return 1.0F; }\n', 'shaders/reader.metal': '#include "shared.h"\n' };

        const { success, printed } = await analyzing(files, path);

        expect(success).toBe(true);
        expect(printed).toContain(`${covered} of 2 shaders covered`);
    });

    it('refuses a path no shader is at or includes', async ({ analyzing }) => {
        await expect(analyzing({ 'shaders/unread.h': '' }, 'shaders/unread.h')).rejects.toSatisfy(matchError(/no shader of shaders is there or includes a file there/v));
    });

    it('compiles again only the shaders that include an edited header', async ({ analyzing }) => {
        const files = { 'shaders/shared.h': 'static inline float shared() { return 1.0F; }\n', 'shaders/reader.metal': '#include "shared.h"\n' };
        await analyzing(files);

        const { printed } = await analyzing({ 'shaders/shared.h': 'static inline float shared() { return 2.0F; }\n' });

        expect(printed).toContain('2 of 2 shaders covered: 1 compiled, 1 unchanged');
    });

    it('compiles once for two runs at once, and again for no content it has seen', async ({ analyzing }) => {
        const runs = await Promise.all([analyzing({}), analyzing({})]);
        await analyzing({ 'shaders/kernel.metal': '#include <metal_stdlib>\n' });
        const returned = await analyzing({});

        expect(runs.map(({ printed }) => /\d+ compiled/v.exec(printed)?.[0]).toSorted()).toStrictEqual(['0 compiled', '1 compiled']);
        expect(returned.printed).toContain('0 compiled, 1 unchanged');
    });

    it.for([
        { case: 'nested counts from memory that end at a constant', rows: 'metal::min(record.count, 64U)', columns: 'metal::clamp(record.inner, 1U, 256U)' },
        { case: 'a count chosen between two constants', rows: '(record.count > 1U ? 8U : 4U)', columns: '4U' },
        { case: 'a count converted from a float before its limit', rows: 'metal::min(uint(as_type<float>(record.count)), 64U)', columns: '4U' },
    ])('passes $case, beside a walk that ends early', async ({ rows, columns }, { analyzing }) => {
        await expect(analyzing(swept(rows, columns))).resolves.toMatchObject({ success: true });
    });

    it.for([
        { case: 'a shader that does not compile', files: { 'shaders/broken.metal': BROKEN }, diagnostic: /shaders\/broken\.metal:1:\d+: error: use of undeclared identifier 'undeclared'/v },
        { case: 'a recursion the compiler keeps', files: { 'shaders/recursive.metal': RECURSIVE }, diagnostic: /shaders\/recursive\.metal:1:1: error: recursion survives compilation/v },
        { case: 'a loop whose count comes from memory', files: swept('record.count', '1U'), diagnostic: /shaders\/swept\.metal:6:1: error: one thread can run ∞ instructions/v },
        { case: 'nested loops with a small limit each and a product no command finishes', files: swept('metal::min(record.count, 16384U)', 'metal::min(record.inner, 16384U)'), diagnostic: /shaders\/swept\.metal:6:1: error: one thread can run \d[\d,]* instructions/v },
        {
            case: 'every shader a broken header stops, stating its fault once',
            files: { 'shaders/shared.h': 'static inline float shared() { return undeclared; }\n', 'shaders/first.metal': '#include "shared.h"\n', 'shaders/second.metal': '#include "shared.h"\n' },
            diagnostic: /^shaders\/shared\.h:1:\d+: error: [^\n]*'undeclared'\n(?:[^\n]*\n){2}stops 2 shaders\n3 of 3 shaders covered/v,
        },
    ])('refuses $case', async ({ files, diagnostic }, { analyzing }) => {
        const { success, printed } = await analyzing(files);

        expect(success).toBe(false);
        expect(printed).toMatch(diagnostic);
    });
});
