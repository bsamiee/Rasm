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

const it = Workspace.it.extend('analyzing', ({ workspace }) => async (files: Readonly<Record<string, string>>) => {
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json'))
        .write({ 'package.json': Formatter.formatJson({ name: 'shaders' }), '.config/metal.cfg': '-ffp-contract=off\n', 'shaders/kernel.metal': '#include <metal_stdlib>\n[[kernel]] void fill(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = 1.0F; }\n', ...files })
        .graph(metal, { checks: ['shaders/**/*.metal'] });
    return workspace.execute(analyze, { graph, project: 'shaders', target: 'check--metal' });
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('analyze executor', () => {
    it('passes valid shaders and writes no diagnostic', async ({ analyzing }) => {
        const written = vi.spyOn(process.stderr, 'write').mockReturnValue(true);

        await expect(analyzing({})).resolves.toStrictEqual({ success: true });
        expect(written).not.toHaveBeenCalled();
    });

    it.for([
        { case: 'nested counts from memory that end at a constant', rows: 'metal::min(record.count, 64U)', columns: 'metal::clamp(record.inner, 1U, 256U)' },
        { case: 'a count chosen between two constants', rows: '(record.count > 1U ? 8U : 4U)', columns: '4U' },
        { case: 'a count converted from a float before its limit', rows: 'metal::min(uint(as_type<float>(record.count)), 64U)', columns: '4U' },
    ])('passes $case, beside a walk that ends early', async ({ rows, columns }, { analyzing }) => {
        await expect(analyzing(swept(rows, columns))).resolves.toStrictEqual({ success: true });
    });

    it.for([
        { case: 'a shader that does not compile', files: { 'shaders/broken.metal': BROKEN }, diagnostic: /shaders\/broken\.metal:1:\d+: error: use of undeclared identifier 'undeclared'/v },
        { case: 'a recursion the compiler keeps', files: { 'shaders/recursive.metal': RECURSIVE }, diagnostic: /shaders\/recursive\.metal:1:1: error: recursion survives compilation/v },
        { case: 'a loop whose count comes from memory', files: swept('record.count', '1U'), diagnostic: /shaders\/swept\.metal:6:1: error: one thread can run ∞ instructions/v },
        { case: 'nested loops with a small limit each and a product no command finishes', files: swept('metal::min(record.count, 16384U)', 'metal::min(record.inner, 16384U)'), diagnostic: /shaders\/swept\.metal:6:1: error: one thread can run \d[\d,]* instructions/v },
    ])('refuses $case and writes its diagnostic to stderr', async ({ files, diagnostic }, { analyzing }) => {
        const written = vi.spyOn(process.stderr, 'write').mockReturnValue(true);

        await expect(analyzing(files)).rejects.toSatisfy(matchError(/Metal static analysis or AIR check failed/v));
        expect(written.mock.calls.map(([chunk]) => String(chunk)).join('')).toMatch(diagnostic);
    });
});
