import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readCatalogs } from '@rasm/creative-cloud-installation/catalogs.node';
import { Array, Effect, Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('fixtures/', import.meta.url));
const PHOTOSHOP = { url: pathToFileURL(`${FIXTURES}Applications/Adobe Photoshop (Beta)/Adobe Photoshop (Beta).app/`), urlSchemes: Option.some(['adbps', 'adobe+phxs', 'adbps+beta']) };
const ILLUSTRATOR = { url: pathToFileURL(`${FIXTURES}Applications/Adobe Illustrator (Beta)/Adobe Illustrator.app/`), urlSchemes: Option.some(['adbai', 'adobe+ilst']) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const declared = (product: typeof PHOTOSHOP, tool: string) =>
    Effect.map(readCatalogs(product).pipe(Effect.provide(layer)), (rows) =>
        Option.getOrUndefined(
            Option.map(
                Array.findFirst(rows, ([key]) => key === tool),
                ([, held]) => held,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readCatalogs, () => {
    it.effect.each([
        { product: PHOTOSHOP, tool: 'paintbrushTool', expected: { label: 'Brush Tool', help: 'https://helpx.adobe.com/photoshop/using/tool-techniques/brush-tool.html' } },
        { product: PHOTOSHOP, tool: 'rulerTool', expected: { label: 'Ruler Tool' } },
        { product: ILLUSTRATOR, tool: 'Adobe Brush Tool', expected: { label: 'Paintbrush Tool', help: 'https://helpx.adobe.com/illustrator/using/tool-techniques/paintbrush-tool.html' } },
        { product: ILLUSTRATOR, tool: 'Adobe Symbol Sprayer Tool', expected: { label: 'Symbol Sprayer Tool', help: 'https://helpx.adobe.com/illustrator/using/tool-techniques/symbol-sprayer-tool.html' } },
    ])('states $tool from the tool techniques of the catalog its host serves', ({ product, tool, expected }) =>
        Effect.map(declared(product, tool), (held) => {
            assert.deepStrictEqual(held, expected);
        }),
    );
    it.effect.each([
        { tool: 'Adobe Brush Tool', source: "Illustrator's catalog shipped in the same bundle" },
        { tool: '', source: 'a catalog item outside the tool techniques' },
    ])('leaves out $source', ({ tool }) =>
        Effect.map(declared(PHOTOSHOP, tool), (held) => {
            assert.isUndefined(held);
        }),
    );
});
