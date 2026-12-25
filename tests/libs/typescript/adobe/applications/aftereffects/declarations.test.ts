import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AfterEffectsDeclarations } from '@rasm/aftereffects/declarations.node';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Option, Struct } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const PAGES = {
    'index.md': '---\ntitle: API\n---\n\n# API\n\n## Browse the API\n\n| Area | Use it to |\n| --- | --- |\n| [Layer](layer.md) | Move a layer. |\n',
    'layer.md': [
        '---\ntitle: Layer\ndescription: "Layer object"\nkeywords:\n  - UXP\n---\n\n# Layer  ',
        '## Properties\n\n| Name | Type | Access | Min Version | Description |\n| :-- | :-- | :-- | :-- | :-- |\n| opacity | *number \\| null* | RW | 25.0 | Opacité de la `couche` ✓ |\n| id | *number* | R |  |  |',
        '## Instance Methods\n\n### rename\n\nReturns: *boolean*\n\nSince: **24.1**\n\nRename the [layer](./layer.md).\n\nKeeps its index.',
        '#### Parameters\n\n| Name | Type | Description |\n| :-- | :-- | :-- |\n| name | *string* | New name |\n| scope |  |  |\n\n<HorizontalLine />',
        '### remove\n\nReturns: *void*\n\n<HorizontalLine />\n',
    ].join('\n\n'),
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('AfterEffectsDeclarations', (suite) => {
    suite.effect(
        'reads each property and method of a reference page with its parameters, and leaves out a page documenting neither',
        Effect.fnUntraced(function* () {
            vi.stubEnv('AFTER_EFFECTS_REFERENCE', yield* temporaryFolder(PAGES));
            const { index, definition } = yield* AfterEffectsDeclarations;
            assert.deepStrictEqual(index.classes, ['Layer']);
            const layerClass = yield* definition('Layer');
            assert(layerClass._tag === 'Class');
            assert.deepStrictEqual(layerClass.description, Option.some('Layer object'));
            assert.deepStrictEqual(layerClass.fields.map(Struct.pick(['name', 'type', 'readonly', 'version', 'description'])), [
                { name: 'opacity', type: Option.some('number | null'), readonly: false, version: Option.some('25.0'), description: Option.some('Opacité de la couche ✓') },
                { name: 'id', type: Option.some('number'), readonly: true, version: Option.none(), description: Option.none() },
            ]);
            assert.deepStrictEqual(
                layerClass.methods.map(({ name, type, version, description, parameters }) => ({ name, type, version, description, parameters: parameters.map(Struct.pick(['name', 'type', 'description'])) })),
                [
                    {
                        name: 'rename',
                        type: Option.some('boolean'),
                        version: Option.some('24.1'),
                        description: Option.some('Rename the layer.\nKeeps its index.'),
                        parameters: [
                            { name: 'name', type: Option.some('string'), description: Option.some('New name') },
                            { name: 'scope', type: Option.none(), description: Option.none() },
                        ],
                    },
                    { name: 'remove', type: Option.some('void'), version: Option.none(), description: Option.none(), parameters: [] },
                ],
            );
        }),
    );
});
