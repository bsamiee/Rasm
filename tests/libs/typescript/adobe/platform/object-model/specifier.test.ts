import { assert, describe, expect, it } from '@effect/vitest';
import { Specifier } from '@rasm/object-model/specifier';
import { Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Step = Schema.Struct({
    separator: Schema.Literals(['/', '//']),
    kind: Schema.Literals(['document', 'page_2', 'text-frame', '@activeDocument']),
    selector: Schema.optionalKey(
        Schema.TaggedUnion({
            Index: { index: Schema.Int },
            Key: { key: Schema.Literals(['name', 'id', 'offset', 'space key', 'parent/path']), value: Schema.Union([Schema.Int, Schema.String, Schema.Literals(['Plan "B"', 'C:\\Proofs\\', String.raw`\u0041 stays text`, 'Plan to print', 'cut]here', '(open', '日本語'])]) },
        }),
    ),
});
const Path = Schema.Union([Schema.Struct({ steps: Schema.Array(Step) }), Schema.Struct({ steps: Schema.NonEmptyArray(Step), end: Schema.NonEmptyArray(Step) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Specifier, () => {
    it.prop(
        'reads back every path it writes, quotes, backslashes, escape-like text, and ranges included',
        { path: Path },
        ({ path }) => {
            const made = Specifier.make(path);
            assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(made.path), Option.some(made));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('reads a range whose first end names an object by a quoted name holding the range word', () => {
        assert.deepStrictEqual(
            Schema.decodeOption(Specifier.FromString)(String.raw`(/document[@name="Plan to \"B\""]/page[0] to /document[0]/page[-1])`),
            Option.some(
                Specifier.make({
                    steps: [
                        { separator: '/', kind: 'document', selector: { _tag: 'Key', key: 'name', value: 'Plan to "B"' } },
                        { separator: '/', kind: 'page', selector: { _tag: 'Index', index: 0 } },
                    ],
                    end: [
                        { separator: '/', kind: 'document', selector: { _tag: 'Index', index: 0 } },
                        { separator: '/', kind: 'page', selector: { _tag: 'Index', index: -1 } },
                    ],
                }),
            ),
        );
    });

    it.each(['document[0]', '/document[1.5]', '/document[@name=Ink]', '/document[@name="Ink"]trailing', '(/document[0]/page[0] to )'])('refuses malformed input %s rather than accepting a valid prefix', (specifier) => {
        assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(specifier), Option.none());
    });

    it.each([
        { text: '/', path: '/', root: true, parent: '/', withoutSelector: '/', isProperty: false, selector: Option.none(), name: Option.none(), leaf: '/' },
        { text: '/document[2]/@color', path: '/document[2]/@color', root: false, parent: '/document[2]', withoutSelector: '/document[2]/@color', isProperty: true, selector: Option.none(), name: Option.none(), leaf: '@color' },
        { text: String.raw`/document[@name="\u0041"]`, path: '/document[@name="A"]', root: false, parent: '/', withoutSelector: '/document', isProperty: false, selector: Option.some({ _tag: 'Key', key: 'name', value: 'A' }), name: Option.some('A'), leaf: 'document[@name="A"]' },
        { text: '/page[-0]', path: '/page[0]', root: false, parent: '/', withoutSelector: '/page', isProperty: false, selector: Option.some({ _tag: 'Index', index: 0 }), name: Option.none(), leaf: 'page[0]' },
        {
            text: '(/document[0]/page[1] to /document[2]/page[-1])',
            path: '(/document[0]/page[1] to /document[2]/page[-1])',
            root: false,
            parent: '/document[0]',
            withoutSelector: '/document[0]/page',
            isProperty: false,
            selector: Option.some({ _tag: 'Index', index: 1 }),
            name: Option.none(),
            leaf: 'page[1] to page[-1]',
        },
    ])('projects $text into canonical specifier views', ({ text, ...expected }) => {
        const { path, root, selector, parent, withoutSelector, isProperty, name, leaf } = Schema.decodeSync(Specifier.FromString)(text);

        expect({ path, root, selector, parent, withoutSelector, isProperty, name, leaf }).toStrictEqual(expected);
    });
});
