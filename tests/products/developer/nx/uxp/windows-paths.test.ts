import uxp from '@rasm/nx-uxp';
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
    'products/apps/adobe/indesign/atelier/manifest.json': '{ "manifestVersion": 5, "id": "app.rasm.atelier.indesign", "name": "Atelier InDesign", "version": "0.1.0", "host": { "app": "ID", "minVersion": "20.0.0" } }',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-uxp under Windows path separators', () => {
    it('states every root, input, output, and cwd as a workspace-relative posix path without leaking workspaceRoot', async ({ workspace }) => {
        const graph = await workspace.write(FILES).graph(uxp, { outputPath: '.artifacts/uxp/{projectName}' });

        const leaked = Record.keys(
            Record.filter(
                Record.map(graph.nodes, ({ data }) => encodeJson(data.targets)),
                (stated) => stated.includes(workspace.root),
            ),
        );

        expect(unportable(graph)).toStrictEqual([]);
        expect(leaked).toStrictEqual([]);
        expect(graph.nodes['app.rasm.atelier.indesign']?.data.root).toBe('products/apps/adobe/indesign/atelier');
    });
});
