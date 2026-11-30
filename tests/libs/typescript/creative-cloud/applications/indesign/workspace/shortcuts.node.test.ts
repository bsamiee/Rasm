import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Array, Effect, HashMap, Option, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('../fixtures/', import.meta.url));
const INDESIGN = { url: pathToFileURL(`${FIXTURES}Applications/Adobe InDesign 2027 (Beta)/Adobe InDesign 2027 (Beta).app/`) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const declared = readShortcuts(INDESIGN).pipe(Effect.provide(layer));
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
        { tool: '24350', action: 'kPageToolActionID 0x5F00 + 30', expected: { shortcut: { key: 'p', modifiers: ['shift'] } } },
        { tool: '22786', action: 'kGoBackActionID 0x5900 + 2', expected: { shortcut: { key: 'pageUp', modifiers: ['command'] } } },
        { tool: '11024', action: 'kClearFillStrokeToolActionID 0x2b00 + 16', expected: { shortcut: { key: '/', modifiers: [] } } },
        { tool: '272', action: 'kClearActionID 0x100 + 16', expected: { shortcut: { key: 'forwardDelete', modifiers: [] } } },
        { tool: '24331', action: 'kShowFrameEdgeActionID 0x5f00 + 11', expected: { shortcut: { key: 'h', modifiers: ['control', 'command'] } } },
        { tool: '118822', action: 'kPointerToolActionID 0x1d000 + 38', expected: { shortcut: { key: 'v', modifiers: [] } } },
    ] as const)('states $action from the Default set in the default context', ({ tool, expected }) =>
        Effect.map(stated(tool), (held) => {
            assert.deepStrictEqual(held, expected);
        }),
    );
    it.effect('leaves out an action bound in the text context alone', () =>
        Effect.map(stated('42248'), (held) => {
            assert.isUndefined(held);
        }),
    );
    it.effect('leaves a toolbar description whole where the shortcuts key none of its tools', () =>
        Effect.gen(function* () {
            const [described, { rows, toolbar }] = yield* Effect.all([
                InterfaceDescription.tools({
                    current: Effect.succeed({ id: 'SELECTION_TOOL', label: 'Selection Tool' }),
                    listed: Effect.succeed([
                        { id: 'SELECTION_TOOL', label: 'SELECTION_TOOL' },
                        { id: 'PEN_TOOL', label: 'PEN_TOOL' },
                    ]),
                    select: () => Effect.void,
                    changes: Stream.empty,
                }).describe({}),
                declared,
            ]);
            assert.deepStrictEqual(InterfaceDescription.fold(described, { tools: HashMap.fromIterable(rows), toolbar }), described);
        }),
    );
});
