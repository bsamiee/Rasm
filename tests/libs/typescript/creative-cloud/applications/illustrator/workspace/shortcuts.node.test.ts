import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/creative-cloud-installation/preferences.node';
import { readShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { Array, Effect, Option, Tuple } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('../fixtures/', import.meta.url));
const ILLUSTRATOR = { url: pathToFileURL(`${FIXTURES}Applications/Adobe Illustrator (Beta)/Adobe Illustrator.app/`), channel: Option.some('beta' as const), version: Option.some('31.1.0') } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const declared = readShortcuts(ILLUSTRATOR).pipe(Effect.provideService(PreferencesFolder, `${FIXTURES}Preferences`), Effect.provide(layer));
const stated = (tool: string) =>
    Effect.map(declared, ({ rows }) =>
        Option.getOrUndefined(
            Option.map(
                Array.findFirst(rows, ([key]) => key === tool),
                ([, held]) => held,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readShortcuts, () => {
    it.effect.each([
        { tool: 'Adobe Brush Tool', expected: { shortcut: { key: 'b', modifiers: [] } } },
        { tool: 'Adobe Select Tool', expected: { shortcut: { key: 'v', modifiers: [] } } },
        { tool: 'Adobe Width Tool', expected: { shortcut: { key: 'w', modifiers: ['shift'] } } },
        { tool: 'Adobe Toggle Drawing Mode', expected: { shortcut: { key: 'd', modifiers: ['shift'] } } },
        { tool: 'Adobe Direct Object Select Tool', expected: {} },
    ] as const)('states $tool from the preset its preferences name', ({ tool, expected }) =>
        Effect.map(stated(tool), (held) => {
            assert.deepStrictEqual(held, expected);
        }),
    );
    it.effect('leaves out menu commands and states no toolbar', () =>
        Effect.map(declared, ({ rows, toolbar }) => {
            assert.notInclude(Array.map(rows, Tuple.get(0)), 'cut2');
            assert.deepStrictEqual(toolbar, []);
        }),
    );
});
