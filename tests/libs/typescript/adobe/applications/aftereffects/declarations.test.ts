import { assert, describe, it } from '@effect/vitest';
import { readAfterEffectsDeclarations } from '@rasm/aftereffects/declarations.node';
import { AfterEffectsProduct } from '@rasm/aftereffects/product.node';
import { Declaration } from '@rasm/object-model/declaration';
import { Effect, Option, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const PAGES = {
    overview: '---\ntitle: Overview\n---\n# Overview\n\n| Area | Use it to |\n| --- | --- |\n| [Marker](marker.md) | Mark a time. |\n',
    marker: [
        '---\nid: "marker"\ntitle: Marker\ndescription: "Note at a time: seconds."\nkeywords:\n  - UXP\n---\n\n# Marker  \n\n```javascript\nconst marker = new aftereffects.Marker();\n```',
        '## Properties\n\n| Name | Type | Access | Min Version | Description |\n| :-- | :-- | :-- | :-- | :-- |\n| comment | *string* | RW | 27.0 | Text of up to `255` bytes, or [none](none.md). |\n| parent | *Layer \\| null* | R | 27.1 |  |',
    ].join('\n\n'),
    layer: [
        '---\ntitle: Layer\n---\n\n# Layer\n\n## Instance Methods',
        '### log\n\nReturns: *boolean*\n\nSince: **27.0**\n\nWrites a line.\n\nReturns nothing in a render engine.\n\n#### Parameters\n\n| Name | Type | Description |\n| :-- | :-- | :-- |\n| text | *string* | The line. |\n| level | *number* | Severity. Optional; defaults to 0. |\n| label | *string* | An optional label. |\n| parent | *object* | Required, unlike the optional parent of ExtendScript. |\n\n<HorizontalLine />',
        '### remove\n\n<HorizontalLine />\n',
    ].join('\n\n'),
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('readAfterEffectsDeclarations', () => {
    it.effect(
        'reads a table of properties into fields, an empty cell as none, and a class its page constructs as constructible',
        Effect.fnUntraced(function* () {
            const { index, declaration } = yield* readAfterEffectsDeclarations([PAGES.overview, PAGES.marker]);
            assert.deepStrictEqual(index.classes, ['Marker']);
            const marker = yield* Effect.filterOrFail(declaration('Marker'), Declaration.guards.Class);
            assert.deepStrictEqual([marker.description, marker.constructible], [Option.some('Note at a time: seconds.'), true]);
            assert.deepStrictEqual(marker.fields.map(Struct.pick(['name', 'type', 'readonly', 'version', 'description'])), [
                { name: 'comment', type: Option.some('string'), readonly: false, version: Option.some('27.0'), description: Option.some('Text of up to 255 bytes, or none.') },
                { name: 'parent', type: Option.some('Layer | null'), readonly: true, version: Option.some('27.1'), description: Option.none() },
            ]);
        }),
    );

    it.effect(
        'reads a section of a method into its result, version, whole prose and parameters, telling which a caller may leave out',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* readAfterEffectsDeclarations([PAGES.layer]);
            const { constructible, methods } = yield* Effect.filterOrFail(declaration('Layer'), Declaration.guards.Class);
            assert.isFalse(constructible);
            assert.deepStrictEqual(methods.map(Struct.pick(['name', 'type', 'version', 'description'])), [
                { name: 'log', type: Option.some('boolean'), version: Option.some('27.0'), description: Option.some('Writes a line.\nReturns nothing in a render engine.') },
                { name: 'remove', type: Option.none(), version: Option.none(), description: Option.none() },
            ]);
            assert.deepStrictEqual(
                methods.flatMap(({ parameters }) => parameters.map(({ name, type, optional }) => [name, type, optional])),
                [
                    ['text', Option.some('string'), false],
                    ['level', Option.some('number'), true],
                    ['label', Option.some('string'), true],
                    ['parent', Option.some('object'), false],
                ],
            );
        }),
    );

    it.effect(
        'refuses a page whose table lacks a column it reads',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(readAfterEffectsDeclarations([PAGES.marker.replaceAll('Access', 'Mode')]));
            assert.strictEqual(failed._tag, 'SchemaError');
            assert.include(failed.message, 'Access');
        }),
    );
});

it.effect('ships a class of each page that documents a member, and none of the overview', () =>
    Effect.map(AfterEffectsProduct.declarations(), ({ index }) => {
        assert.includeMembers([...index.classes], ['Application', 'CompItem', 'ImportOptions', 'Property', 'RenderQueue']);
        assert.isEmpty(index.classes.filter((name) => name.includes(' ')));
    }),
);
