import chrome from '@rasm/nx-chrome';
import { it, unportable } from '@rasm/testing/nx';
import { Option, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const encodeJson = (value: unknown) => Option.getOrElse(Schema.encodeOption(Json)(value), () => '');

const FILES = {
    'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }',
    'package.json': '{ "name": "repo", "private": true }',
    'products/apps/chrome/mezrab/manifest.json': '{ "manifest_version": 3, "name": "Mezrab", "version": "1.2.3" }',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome under Windows path separators', () => {
    it('states every root, input, output, and cwd as a workspace-relative posix path without leaking workspaceRoot', async ({ workspace }) => {
        const graph = await workspace.write(FILES).graph(chrome, { outputPath: '.artifacts/chrome/{projectName}' });

        const leaked = Record.keys(
            Record.filter(
                Record.map(graph.nodes, ({ data }) => encodeJson(data.targets)),
                (stated) => stated.includes(workspace.root),
            ),
        );

        expect(unportable(graph)).toStrictEqual([]);
        expect(leaked).toStrictEqual([]);
        expect(graph.nodes['mezrab']?.data.root).toBe('products/apps/chrome/mezrab');
    });
});
