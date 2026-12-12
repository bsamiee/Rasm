import { assert, describe, it } from '@effect/vitest';
import { MediaEncoderDeclarations } from '@rasm/mediaencoder/scripting/declarations';
import { Array, Effect, Option, Struct } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(MediaEncoderDeclarations.decode, () => {
    it.effect(
        'maps host flags, optional types, constructors, and unnamed parameters into declaration fields and methods',
        Effect.fnUntraced(function* () {
            const { index, definition } = yield* MediaEncoderDeclarations.decode(`[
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
]`);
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
});
