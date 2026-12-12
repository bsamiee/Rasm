import chrome from '@rasm/nx-chrome';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-chrome hybrid packaging', () => {
    it('wires pack and install solely to build--vite for hybrid Vite and emitting TypeScript extensions', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'hybrid/manifest.json': '{ "manifest_version": 3, "name": "Hybrid", "version": "1.0.0" }',
                'hybrid/vite.config.ts': 'export default {};',
                'hybrid/tsconfig.json': '{ "files": [], "references": [{ "path": "./tsconfig.lib.json" }] }',
                'hybrid/tsconfig.lib.json': '{ "compilerOptions": { "composite": true, "emitDeclarationOnly": true, "outDir": "./dist" } }',
                'vite-only/manifest.json': '{ "manifest_version": 3, "name": "ViteOnly", "version": "1.0.0" }',
                'vite-only/vite.config.ts': 'export default {};',
                'vite-only/tsconfig.json': '{ "compilerOptions": { "noEmit": true } }',
            })
            .graph(chrome);

        expect({
            hybridPack: graph.nodes['hybrid']?.data.targets?.['pack']?.dependsOn,
            hybridInstall: graph.nodes['hybrid']?.data.targets?.['install']?.dependsOn,
            viteOnlyPack: graph.nodes['vite-only']?.data.targets?.['pack']?.dependsOn,
            viteOnlyInstall: graph.nodes['vite-only']?.data.targets?.['install']?.dependsOn,
        }).toStrictEqual({
            hybridPack: ['build--vite'],
            hybridInstall: ['build--vite'],
            viteOnlyPack: ['build{,--*}'],
            viteOnlyInstall: ['build{,--*}'],
        });
    });
});
