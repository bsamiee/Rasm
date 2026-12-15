import plugin from '@rasm/nx-workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const repository = {
    'package.json': '{ "name": "repo", "private": true }',
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*"] } }',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace root', () => {
    it.for([
        { case: 'package.json', files: { 'package.json': '{ "name": "repo" }' } },
        { case: 'project.json', files: { 'project.json': '{ "name": "repo" }' } },
        { case: 'both manifests', files: { 'package.json': '{ "name": "repo" }', 'project.json': '{ "name": "repo" }' } },
    ])('infers artifact cleanup for a root with $case', async ({ files }, { workspace }) => {
        const graph = await workspace.write(files).graph(plugin, { cleanTargetName: 'purge' });

        expect(graph.nodes['repo']?.data.targets).toMatchObject({
            purge: {
                executor: '@rasm/nx:clean',
                parallelism: false,
                options: { folders: [{ variable: 'ARTIFACTS_DIR' }], cacheFolders: [{ variable: 'CACHE_DIR' }] },
                configurations: { cache: { cache: true } },
            },
        });
    });

    it('delegates the root conformance check and tracks the workspace project owning its rule', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["rules"] }',
                'nx.json': '{ "conformance": { "rules": [{ "rule": "./rules/example/rule.ts" }] } }',
                'rules/package.json': '{ "name": "local-rules", "private": true }',
                'rules/example/rule.ts': '',
            })
            .graph(plugin);

        const targets = graph.nodes['repo']?.data.targets;

        expect(targets?.['check']?.dependsOn).toStrictEqual([{ target: 'check--*', params: 'forward' }]);
        expect(targets?.['check--conformance']?.options).toHaveProperty('command', expect.stringMatching(/\bnx conformance:check$/u));
        expect(targets?.['check--conformance']?.inputs).toContainEqual({ input: 'default', projects: ['local-rules'] });
        expect(targets?.['check--conformance']?.inputs).not.toContain('{workspaceRoot}/**/Cargo.toml');
    });

    it.for(['.github/workflows/ci.yml', 'support/bootstrap/action.yaml'])('infers the Actions update when %s appears', async (file, { workspace }) => {
        const before = await workspace.write(repository).graph(plugin);
        const after = await workspace.write({ [file]: 'name: CI\n' }).graph(plugin);

        expect(before.nodes['repo']?.data.targets?.['upgrade']).toBeUndefined();
        expect(after.nodes['repo']?.data.targets).toMatchObject({
            upgrade: {
                executor: '@rasm/nx:upgrade',
                inputs: [],
                metadata: { technologies: ['github-actions'] },
                options: { commands: [{ apply: ['bash', '-c', expect.stringContaining('jactionlint update --apply'), 'actions', 'apply', file], preview: ['bash', '-c', expect.stringContaining('gh-actions-lock --no-narrow'), 'actions', 'preview', file] }] },
            },
        });
    });
});

describe('override rows', () => {
    it('does not bridge package.json scripts or top-level targets into verb aggregates', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["lib"] }',
                'lib/package.json': Formatter.formatJson({
                    name: 'lib',
                    scripts: { 'check--custom': 'echo ok' },
                    targets: { 'check--raw': { command: 'true' } },
                }),
            })
            .graph(plugin);

        expect(graph.nodes['lib']?.data.targets?.['check']).toBeUndefined();
    });
});
