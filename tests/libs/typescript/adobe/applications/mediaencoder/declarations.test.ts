import { assert, describe, it } from '@effect/vitest';
import { MediaEncoderDeclarations } from '@rasm/mediaencoder/declarations.node';
import { Array, Effect, Option, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(MediaEncoderDeclarations.decode, () => {
    it.effect(
        'lists a class documenting no members',
        Effect.fnUntraced(function* () {
            const { index } = yield* MediaEncoderDeclarations.decode('[{ "name": "RenderJob", "properties": null, "methods": null }]');
            assert.deepStrictEqual(index.classes, ['RenderJob']);
        }),
    );

    it.effect(
        'reads the access, receiver and asynchrony of properties',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* MediaEncoderDeclarations.decode(`[{ "name": "EncoderManager", "methods": null, "properties": [
                { "name": "VERSION", "dataType": " string ", "propKind": "class", "propType": "readOnly", "async": "false" },
                { "name": "enabled", "dataType": "boolean", "propKind": "instance", "propType": "readWrite", "async": "true" }
            ] }]`);
            const manager = yield* declaration('EncoderManager');
            assert(manager._tag === 'Class');
            assert.deepStrictEqual(Array.map(manager.fields, Struct.pick(['name', 'type', 'readonly', 'static', 'async'])), [
                { name: 'VERSION', type: Option.some('string'), readonly: true, static: true, async: false },
                { name: 'enabled', type: Option.some('boolean'), readonly: false, static: false, async: true },
            ]);
        }),
    );

    it.effect(
        'reads a constructor as constructibility, and an unnamed parameter by its position',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* MediaEncoderDeclarations.decode(`[{ "name": "EncoderManager", "properties": null, "methods": [
                { "propKind": "constructor" },
                { "name": "encode", "dataType": "boolean", "propKind": "instance", "async": "true", "params": [{ "name": "preset", "dataType": "", "optional": "true" }, { "dataType": "string", "optional": "false" }] }
            ] }]`);
            const manager = yield* declaration('EncoderManager');
            assert(manager._tag === 'Class');
            assert.isTrue(manager.constructible);
            assert.deepStrictEqual(manager.methods.map(Struct.get('name')), ['encode']);
            assert.deepStrictEqual(
                Array.flatMap(manager.methods, ({ parameters }) => Array.map(parameters, Struct.pick(['name', 'type', 'optional']))),
                [
                    { name: 'preset', type: Option.none(), optional: true },
                    { name: 'arguments[1]', type: Option.some('string'), optional: false },
                ],
            );
        }),
    );
});
