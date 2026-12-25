import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Dtcg } from '@rasm/color/formats/dtcg';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Array, Equal, Formatter, Order, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const BLUE = { _tag: 'Color', color: Color.of(spaces.sRGB, [0.2, 0.4, 0.8]) } as const;

const $value = { colorSpace: 'srgb', components: [0.2, 0.4, 0.8] };

const small = { $type: 'dimension', $value: { value: 4, unit: 'px' } };

const makeSwatches = (...names: readonly string[]) => names.map((name) => Palette.Swatch.make({ name, value: BLUE }));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Dtcg, () => {
    it('writes a color as the Design Tokens format states it', () => {
        const orange = Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) }, kind: 'spot' })] });
        assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(Schema.encodeSync(Dtcg())(orange)), { A: { $type: 'color', $value: { colorSpace: 'srgb', components: [1, 0.5, 0], hex: '#ff8000' } } });
    });

    it('shows a device color in sRGB and keeps its ink under an extension', () => {
        const cyan = { _tag: 'Cmyk', c: 1, m: 0, y: 0, k: 0.2 } as const;
        const text = Schema.encodeSync(Dtcg({ extension: 'com.example.swatch' }))(Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value: cyan, kind: 'spot' })] }));
        assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(text), { A: { $type: 'color', $value: { colorSpace: 'srgb', components: [0, 0.8, 0.8], hex: '#00cccc' }, $extensions: { 'com.example.swatch': { kind: 'spot', device: cyan } } } });
        assert.deepStrictEqual(
            [Dtcg({ extension: 'com.example.swatch' }), Dtcg()].flatMap((codec) => Schema.decodeSync(codec)(text).swatches),
            [Palette.Swatch.make({ name: 'A', value: cyan, kind: 'spot' }), Palette.Swatch.make({ name: 'A', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0, 0.8, 0.8]) } })],
        );
    });

    it('nests the groups a name states, a root color among them', () => {
        const palette = Palette.make({ groups: [{ name: 'brand', swatches: makeSwatches('', 'accent', 'accent.dark.hover', 'accent.light') }] });
        const text = Schema.encodeSync(Dtcg())(palette);
        const token = { $type: 'color', $value: { ...$value, hex: '#3366cc' } };
        assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(text), { brand: { $type: 'color', $root: token, accent: { $root: token, dark: { hover: token }, light: token } } });
        assert.deepStrictEqual(Schema.decodeSync(Dtcg())(text), palette);
    });

    it.each([
        { name: 'an alias, whose type is that of its color', document: { base: { $type: 'color', $value }, link: { $value: '{base}' } }, swatches: ['base', 'link'], groups: [] },
        { name: 'an alias to a dimension inside a group of colors', document: { space: small, brand: { $type: 'color', one: { $value }, gap: { $value: '{space}' } } }, swatches: [], groups: [['one']] },
        { name: 'the root color of a group, which takes the type of the group', document: { brand: { $type: 'color', $root: { $value }, deep: { one: { $value: '{brand.$root}' } } } }, swatches: [], groups: [['', 'deep.one']] },
        {
            name: 'JSON pointers to a value, a token and one component',
            document: { 'a/b': { $type: 'color', $value }, value: { $type: 'color', $ref: '#/a~1b/$value' }, token: { $ref: '#/a~1b' }, component: { $type: 'color', $value: { colorSpace: 'srgb', components: [0.2, { $ref: '#/a~1b/$value/components/1' }, 0.8] } } },
            swatches: ['a/b', 'value', 'token', 'component'],
            groups: [],
        },
        {
            name: 'a group that extends another, its own type and tokens first',
            document: { base: { $type: 'color', plain: { $value }, deep: { held: { $value }, replaced: small } }, wide: { $extends: '{base}', $type: 'dimension', deep: { replaced: { $type: 'color', $value }, inner: { $ref: '#/base/deep' } }, added: { $value: '{wide.deep.held}' }, gap: { $value: small.$value } } },
            swatches: [],
            groups: [
                ['plain', 'deep.held'],
                ['deep.replaced', 'deep.inner.held', 'deep.held', 'added', 'plain'],
            ],
        },
        { name: 'a group under the reserved name, apart from its sibling', document: { $type: 'color', brand: { a: { $value }, $root: { a: { $value } } } }, swatches: [], groups: [['a', '$root.a']] },
        { name: 'a fallback it has no use for, and a group still empty', document: { base: { $type: 'color', $value: { ...$value, hex: null } }, planned: { $description: 'none yet' } }, swatches: ['base'], groups: [[]] },
        { name: 'a file of other tokens, whose groups hold no color', document: { $type: 'color', base: { $value }, space: { $type: 'dimension', small } }, swatches: ['base'], groups: [] },
    ])('reads $name', ({ document, swatches, groups }) => {
        const palette = Schema.decodeSync(Dtcg())(Formatter.formatJson(document));
        assert.deepStrictEqual(
            palette.swatches.map(({ name }) => name),
            swatches,
        );
        assert.deepStrictEqual(
            palette.groups.map((group) => group.swatches.map(({ name }) => name).toSorted()),
            groups.map((names) => Array.sort(names, Order.String)),
        );
        assert.deepStrictEqual(
            palette.allSwatches.filter(({ value }) => !Equal.equals(value, BLUE)),
            [],
        );
    });

    it.each([
        { name: 'aliases in a cycle', document: { $type: 'color', a: { $value: '{b}' }, b: { $value: '{a}' } }, says: 'Expected reference that does not lead back to itself\n  at ["a"]' },
        { name: 'groups that extend each other', document: { a: { $extends: '{b}' }, b: { $extends: '{a}' } }, says: 'Expected reference that does not lead back to itself\n  at ["a"]' },
        { name: 'a group that extends one it sits in', document: { $type: 'color', brand: { one: { $value }, deep: { $extends: '{brand}' } } }, says: 'Expected reference that does not lead back to itself\n  at ["brand"]["deep"]["deep"]' },
        { name: 'an alias to no token', document: { $type: 'color', ok: { $value }, a: { $value: '{b}' } }, says: 'Expected b, which a reference names\n  at ["a"]' },
        { name: 'an alias to a group, whose root color has a path of its own', document: { $type: 'color', brand: { $root: { $value } }, a: { $value: '{brand}' } }, says: 'Expected $value, which a reference names\n  at ["a"]' },
        { name: 'a token without a type', document: { a: { $value } }, says: 'Expected type, of its own, its reference or its group\n  at ["a"]' },
        { name: 'a token that is a group as well', document: { $type: 'color', a: { $value, dark: { $value } } }, says: 'Expected token or a group, not both\n  at ["a"]' },
        { name: 'a component that is no number', document: { a: { b: { $type: 'color', $value: { colorSpace: 'srgb', components: [0, '1', 0] } } } }, says: 'Expected number | "none"\n  at ["a"]["b"]["$value"]["components"][1]' },
    ])('says where a file holds $name', ({ document, says }) => {
        assert.strictEqual(Schema.decodeResult(Dtcg())(Formatter.formatJson(document)).pipe(Result.flip, Result.getOrThrow).message, says);
    });

    it('refuses text that is not JSON', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Dtcg())('{ not valid json')));
    });

    it.each([
        { name: 'a reserved name', palette: { swatches: makeSwatches('$reserved') }, path: '$reserved' },
        { name: 'one name twice', palette: { swatches: makeSwatches('A', 'A') }, path: 'A' },
        { name: 'one name for a color and a group', palette: { swatches: makeSwatches('A'), groups: [{ name: 'A', swatches: makeSwatches('B') }] }, path: 'A' },
        { name: 'no name outside a group', palette: { swatches: makeSwatches('') }, path: '' },
        { name: 'a name that would open a group', palette: { swatches: makeSwatches('A.B') }, path: 'A.B' },
        { name: 'braces in a name', palette: { groups: [{ name: 'G', swatches: makeSwatches('ok', '{A}') }] }, path: '{A}' },
        { name: 'two root colors of a group', palette: { groups: [{ name: 'G', swatches: makeSwatches('', '') }] }, path: '' },
    ])('refuses to write $name and names it', ({ palette, path }) => {
        assert.strictEqual(Schema.encodeResult(Dtcg())(Palette.make(palette)).pipe(Result.flip, Result.getOrThrow).message, `Expected name of its own without braces, a leading $ or, outside a group, a dot\n  at ["${path}"]`);
    });
});
