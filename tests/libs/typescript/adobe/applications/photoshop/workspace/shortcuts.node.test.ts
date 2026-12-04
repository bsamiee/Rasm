import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences.node';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { readShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { Array, Effect, HashMap, Option, Stream, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('../fixtures/', import.meta.url));
const PHOTOSHOP = { url: pathToFileURL(`${FIXTURES}Applications/Adobe Photoshop (Beta)/Adobe Photoshop (Beta).app/`), channel: Option.some('beta' as const) } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const declared = Effect.map(readShortcuts(PHOTOSHOP).pipe(Effect.provideService(PreferencesFolder, `${FIXTURES}Preferences`), Effect.provide(layer)), ({ rows, toolbar }) => ({ tools: HashMap.fromIterable(rows), toolbar }));
const folded = Effect.fnUntraced(function* (current: { readonly id: string; readonly label: string }, listed: Option.Option<readonly { readonly id: string; readonly label: string; readonly help?: string }[]> = Option.none()) {
    const [described, tools] = yield* Effect.all([InterfaceDescription.fromToolbar({ current: Effect.succeed(current), ...Option.getOrUndefined(Option.map(listed, (each) => ({ listed: Effect.succeed(each) }))), select: () => Effect.void, changes: Stream.empty }).describe({}), declared]);
    const folding = InterfaceDescription.applyTools(described, { tools: tools.tools, toolbar: tools.toolbar.flat() });
    const choice = Array.findFirst(Array.flatMap(folding.containers, Struct.get('controls')), ({ kind }) => kind === 'choice');
    const options = Array.map(
        Option.getOrElse(
            Option.flatMap(choice, (control) => Option.fromUndefinedOr(control.options)),
            Array.empty,
        ),
        ({ locator, ...facts }) => [Array.lastNonEmpty(locator)[1], facts] as const,
    );
    return { tools, value: Option.getOrUndefined(Option.flatMap(choice, ({ value }) => Option.fromUndefinedOr(value))), options, pointer: folding.pointer };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readShortcuts, () => {
    it.effect.each([
        { tool: '$lmvr', expected: { label: 'Move Tool', shortcut: { key: 'v', modifiers: [] } } },
        { tool: '$slbr', expected: { label: 'Selection Brush Tool', shortcut: { key: 'l', modifiers: [] } } },
        { tool: '$pntb', expected: { label: 'Brush Tool', shortcut: { key: 'b', modifiers: [] } } },
        { tool: '$srmt', expected: { label: 'Single Row Marquee Tool' } },
    ])('states $tool from its active shortcut set', ({ tool, expected }) =>
        Effect.map(declared, ({ tools }) => {
            assert.deepStrictEqual(Option.getOrUndefined(HashMap.get(tools, tool)), expected);
        }),
    );
    it.effect('leaves out a tool of the Select and Mask taskspace', () =>
        Effect.map(declared, ({ tools }) => {
            assert.isFalse(HashMap.has(tools, '$SLre'));
        }),
    );
    it.effect('groups the toolbar slots of its toolbar file by charID', () =>
        Effect.map(declared, ({ toolbar }) => {
            assert.strictEqual(toolbar.length, 22);
            assert.deepStrictEqual(toolbar.slice(0, 3), [
                ['$arwT', '$ArtT'],
                ['$rgmt', '$elmt', '$srmt', '$scmt'],
                ['$slbr', '$laso', '$pgon', '$mlas'],
            ]);
        }),
    );
});

describe('readShortcuts folded into a toolbar description', () => {
    it.effect('lists each toolbar slot once with the name and shortcut of its active set, the current tool keyed by its charID', () =>
        Effect.map(folded({ id: '$pntb', label: 'Brush Tool' }), ({ tools, value, options, pointer }) => {
            assert.deepStrictEqual(pointer, { tool: 'Brush Tool', shortcut: { key: 'b', modifiers: [] } });
            assert.deepStrictEqual(value, { _tag: 'text', value: '$pntb' });
            assert.deepStrictEqual(options.slice(0, 7), [
                ['$arwT', { label: '$arwT' }],
                ['$ArtT', { label: '$ArtT' }],
                ['$rgmt', { label: '$rgmt' }],
                ['$elmt', { label: '$elmt' }],
                ['$srmt', { label: 'Single Row Marquee Tool' }],
                ['$scmt', { label: '$scmt' }],
                ['$slbr', { label: 'Selection Brush Tool', shortcut: { key: 'l', modifiers: [] } }],
            ]);
            assert.strictEqual(options.length, new Set(tools.toolbar.flat()).size);
        }),
    );
    it.effect('keeps the label and help a host lists, filling a label equal to its key and each unstated shortcut', () =>
        Effect.map(
            folded(
                { id: '$slbr', label: '$slbr' },
                Option.some([
                    { id: '$pntb', label: 'Pinsel', help: 'Malt mit der Vordergrundfarbe' },
                    { id: '$slbr', label: '$slbr' },
                ]),
            ),
            ({ value, options, pointer }) => {
                assert.deepStrictEqual(options.slice(0, 2), [
                    ['$pntb', { label: 'Pinsel', help: 'Malt mit der Vordergrundfarbe', shortcut: { key: 'b', modifiers: [] } }],
                    ['$slbr', { label: 'Selection Brush Tool', shortcut: { key: 'l', modifiers: [] } }],
                ]);
                assert.deepStrictEqual(value, { _tag: 'text', value: 'Selection Brush Tool' });
                assert.deepStrictEqual(pointer, { tool: 'Selection Brush Tool', shortcut: { key: 'l', modifiers: [] } });
            },
        ),
    );
});
