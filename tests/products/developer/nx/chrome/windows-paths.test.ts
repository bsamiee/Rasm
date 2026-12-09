import chrome from '@rasm/nx-chrome';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/nx/windows-path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome under Windows path separators', () => {
    it('states every root, input, output, and cwd as a workspace-relative posix path without leaking workspaceRoot', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
                'package.json': '{ "name": "repo", "private": true }',
                'products/apps/chrome/mezrab/manifest.json': '{ "manifest_version": 3, "name": "Mezrab", "version": "1.2.3" }',
            })
            .graph(chrome, { outputPath: '.artifacts/chrome/{projectName}' });

        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(Record.keys(Record.filter(graph.nodes, ({ data }) => Formatter.formatJson(data.targets).includes(workspace.root)))).toStrictEqual([]);
        expect(graph.nodes['mezrab']?.data.root).toBe('products/apps/chrome/mezrab');
    });
});
