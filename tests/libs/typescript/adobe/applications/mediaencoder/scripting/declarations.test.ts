import { assert, describe, it } from '@effect/vitest';
import { MediaEncoderDeclarations } from '@rasm/mediaencoder/scripting/declarations';
import { Array, Effect, FileSystem, Option, Path, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = `[
    {
        "name": "EncoderManager",
        "properties": [
            { "name": "VERSION", "dataType": " string ", "propKind": "class", "propType": "readOnly", "async": "false" },
            { "name": "enabled", "dataType": "boolean", "propKind": "instance", "propType": "readWrite", "async": "true" }
        ],
        "methods": [
            { "propKind": "constructor" },
            {
                "name": "encode",
                "dataType": " boolean ",
                "propKind": "instance",
                "async": "true",
                "params": [{ "name": "preset", "dataType": "", "optional": "true" }, { "dataType": "string", "optional": "false" }]
            },
            { "name": "current", "dataType": "EncoderManager", "propKind": "class", "async": "false", "params": [] }
        ]
    },
    { "name": "RenderJob", "properties": null, "methods": null }
]`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(MediaEncoderDeclarations.decode, () => {
    it.effect(
        'maps host flags, optional types, constructors, and unnamed parameters into declaration fields and methods',
        Effect.fnUntraced(function* () {
            const { index, definition } = yield* MediaEncoderDeclarations.decode(MANIFEST);
            assert.deepStrictEqual(index.classes, ['EncoderManager', 'RenderJob']);
            const { constructible, fields, methods } = yield* definition('EncoderManager');
            assert.isTrue(constructible);
            assert.deepStrictEqual(Array.map(fields, Struct.pick(['name', 'type', 'readonly', 'static', 'async'])), [
                { name: 'VERSION', type: Option.some('string'), readonly: true, static: true, async: false },
                { name: 'enabled', type: Option.some('boolean'), readonly: false, static: false, async: true },
            ]);
            assert.deepStrictEqual(
                Array.map(methods, ({ parameters, ...method }) => ({ ...Struct.pick(method, ['name', 'type', 'static', 'async']), parameters: Array.map(parameters, Struct.pick(['name', 'type', 'optional'])) })),
                [
                    {
                        name: 'encode',
                        type: Option.some('boolean'),
                        static: false,
                        async: true,
                        parameters: [
                            { name: 'preset', type: Option.none(), optional: true },
                            { name: 'arguments[1]', type: Option.some('string'), optional: false },
                        ],
                    },
                    { name: 'current', type: Option.some('EncoderManager'), static: true, async: false, parameters: [] },
                ],
            );
        }),
    );

    it.effect(
        'treats absent member arrays as an empty, nonconstructible class',
        Effect.fnUntraced(function* () {
            const { definition } = yield* MediaEncoderDeclarations.decode(MANIFEST);
            assert.deepStrictEqual(Struct.pick(yield* definition('RenderJob'), ['constructible', 'fields', 'methods']), { constructible: false, fields: [], methods: [] });
        }),
    );

    it.effect.each(['not JSON', '[{"name":"Encoder","properties":[],"methods":[{"name":"encode","dataType":"boolean","propKind":"instance","async":"maybe","params":[]}]}]'])('rejects an invalid manifest: %s', (text) =>
        Effect.gen(function* () {
            assert.instanceOf(yield* Effect.flip(MediaEncoderDeclarations.decode(text)), Schema.SchemaError);
        }),
    );
});

it.effect(
    'reads the scripting manifest relative to the application bundle',
    Effect.fnUntraced(function* () {
        const readFileString = vi.fn<FileSystem.FileSystem['readFileString']>(() => Effect.succeed(MANIFEST));
        const { index } = yield* MediaEncoderDeclarations.read(new URL('file:///Applications/Adobe%20Media%20Encoder.app/')).pipe(Effect.provide(Path.layer), Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString })));
        assert.deepStrictEqual(readFileString.mock.calls, [['/Applications/Adobe Media Encoder.app/Contents/Resources/json/ScriptingAPIManifest.json']]);
        assert.deepStrictEqual(index.classes, ['EncoderManager', 'RenderJob']);
    }),
);
