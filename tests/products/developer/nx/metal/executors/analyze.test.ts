import metal from '@rasm/nx-metal';
import { analyze } from '@rasm/nx-metal/executors/analyze/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BROKEN = '[[kernel]] void broken(device float* output [[buffer(0)]]) { output[0] = undeclared; }\n';
const RECURSIVE = 'static int depth(device const int* tree, int node) { return node < 0 ? 0 : 1 + depth(tree, tree[node]) + depth(tree, tree[node + 1]); }\n[[kernel]] void walk(device const int* tree [[buffer(0)]], device int* output [[buffer(1)]]) { output[0] = depth(tree, 0); }\n';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = Workspace.it.extend('analyzing', ({ workspace }) => async (files: Readonly<Record<string, string>>, overrides: { readonly dryRun?: boolean } = {}) => {
    const graph = await workspace
        .install(import.meta.resolve('@rasm/nx-metal/package.json'), import.meta.resolve('@rasm/nx/package.json'))
        .write({ 'package.json': Formatter.formatJson({ name: 'shaders' }), '.config/metal.cfg': '-ffp-contract=off\n', 'shaders/kernel.metal': '#include <metal_stdlib>\n[[kernel]] void fill(device float* output [[buffer(0)]], uint index [[thread_position_in_grid]]) { output[index] = 1.0F; }\n', ...files })
        .graph(metal, { checks: ['shaders/**/*.metal'] });
    return workspace.execute(analyze, { graph, project: 'shaders', target: 'check--metal' }, overrides);
});

describe('analyze executor', () => {
    it.for([
        { case: 'valid shaders', files: {}, inputs: undefined, overrides: {} },
        { case: 'a broken shader that NX_METAL_INPUTS leaves out', files: { 'shaders/broken.metal': BROKEN }, inputs: Formatter.formatJson(['shaders/kernel.metal']), overrides: {} },
        { case: 'a broken shader where NX_METAL_INPUTS names no file', files: { 'shaders/broken.metal': BROKEN }, inputs: '[]', overrides: {} },
        { case: 'a broken shader in a dry run', files: { 'shaders/broken.metal': BROKEN }, inputs: undefined, overrides: { dryRun: true } },
    ])('passes $case and writes no diagnostic', async ({ files, inputs, overrides }, { analyzing }) => {
        vi.stubEnv('NX_METAL_INPUTS', inputs);
        const written = vi.spyOn(process.stderr, 'write').mockReturnValue(true);

        await expect(analyzing(files, overrides)).resolves.toStrictEqual({ success: true });
        expect(written).not.toHaveBeenCalled();
    });

    it.for([
        { case: 'a shader that does not compile', files: { 'shaders/broken.metal': BROKEN }, diagnostic: /shaders\/broken\.metal:1:\d+: error: use of undeclared identifier 'undeclared'/v },
        { case: 'a recursion the compiler keeps', files: { 'shaders/recursive.metal': RECURSIVE }, diagnostic: /shaders\/recursive\.metal:1:1: error: recursion survives compilation/v },
    ])('refuses $case and writes its diagnostic to stderr', async ({ files, diagnostic }, { analyzing }) => {
        vi.stubEnv('NX_METAL_INPUTS', undefined);
        const written = vi.spyOn(process.stderr, 'write').mockReturnValue(true);

        await expect(analyzing(files)).rejects.toSatisfy(matchError(/Metal static analysis or AIR recursion check failed/v));
        expect(written.mock.calls.map(([chunk]) => String(chunk)).join('')).toMatch(diagnostic);
    });
});
