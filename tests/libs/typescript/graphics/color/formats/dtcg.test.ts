import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Dtcg } from '@rasm/color/formats/dtcg';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Formatter, Function, Result, Schema } from 'effect';
import { studio } from '#/formats/palette.fixture';

// --- [FIXTURES] ------------------------------------------------------------------------

const BLUE = { _tag: 'Color', color: Color.of(spaces.sRGB, [0.2, 0.4, 0.8]) } as const;

const $value = { colorSpace: 'srgb', components: [0.2, 0.4, 0.8] };

// --- [TESTS] ---------------------------------------------------------------------------

describe(Dtcg, () => {
    it('writes a color as the Design Tokens format states it', () => {
        const orange = Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) }, kind: 'spot' })] });
        assert.deepStrictEqual(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(Schema.encodeSync(Dtcg())(orange)), { A: { $type: 'color', $value: { colorSpace: 'srgb', components: [1, 0.5, 0], hex: '#ff8000' } } });
    });

    it('keeps kinds and device colors under an extension', () => {
        const codec = Dtcg({ extension: 'com.example.swatch' });
        assert.deepStrictEqual(Schema.decodeSync(codec)(Schema.encodeSync(codec)(studio)), studio);
    });

    it.each([
        { name: 'an alias, whose type is that of its color', document: { base: { $type: 'color', $value }, link: { $value: '{base}' } }, swatches: ['base', 'link'], groups: [] },
        { name: 'the root color of a group, which takes the type of the group', document: { brand: { $type: 'color', $root: { $value }, deep: { one: { $value } } } }, swatches: [], groups: [['', 'deep.one']] },
        { name: 'a file of other tokens, whose groups hold no color', document: { $type: 'color', base: { $value }, space: { $type: 'dimension', small: { $value: { value: 4, unit: 'px' } } } }, swatches: ['base'], groups: [] },
    ])('reads $name', ({ document, swatches, groups }) => {
        const palette = Schema.decodeSync(Dtcg())(Formatter.formatJson(document));
        assert.deepStrictEqual([palette.swatches.map(({ name }) => name), palette.groups.map((group) => group.swatches.map(({ name }) => name))], [swatches, groups]);
        assert.isTrue(palette.allSwatches.every(({ value }) => Palette.Swatch.fields.value.match(value, { Color: ({ color }) => color.equals(BLUE.color), Cmyk: Function.constFalse, Gray: Function.constFalse })));
    });

    it.each([
        { name: 'text that is not JSON', text: '{ not valid json' },
        { name: 'aliases in a cycle', text: Formatter.formatJson({ $type: 'color', a: { $value: '{b}' }, b: { $value: '{a}' } }) },
        { name: 'an alias to no token', text: Formatter.formatJson({ $type: 'color', a: { $value: '{b}' } }) },
        { name: 'a token without a type', text: Formatter.formatJson({ a: { $value } }) },
    ])('refuses $name', ({ text }) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Dtcg())(text)));
    });

    it.each([
        { name: 'a reserved name', names: ['$reserved'] },
        { name: 'one name twice', names: ['A', 'A'] },
    ])('refuses to write swatches of $name', ({ names }) => {
        const palette = Palette.make({ swatches: names.map((name) => Palette.Swatch.make({ name, value: BLUE })) });
        assert.isTrue(Result.isFailure(Schema.encodeResult(Dtcg())(palette)));
    });
});
