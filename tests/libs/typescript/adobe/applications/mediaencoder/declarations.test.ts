import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { readMediaEncoderDeclarations } from '@rasm/mediaencoder/declarations.node';
import { MediaEncoderProduct } from '@rasm/mediaencoder/product.node';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Effect, Option, Path, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('readMediaEncoderDeclarations', () => {
    it.effect(
        'lists a class documenting no members',
        Effect.fnUntraced(function* () {
            const { index } = yield* readMediaEncoderDeclarations('[{ "name": "RenderJob", "properties": null, "methods": null }]');
            assert.deepStrictEqual(index.classes, ['RenderJob']);
        }),
    );

    it.effect(
        'reads the access, receiver and asynchrony of properties',
        Effect.fnUntraced(function* () {
            const { declaration } = yield* readMediaEncoderDeclarations(`[{ "name": "EncoderManager", "methods": null, "properties": [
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
            const { declaration } = yield* readMediaEncoderDeclarations(`[{ "name": "EncoderManager", "properties": null, "methods": [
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

it.effect(
    'reads its classes out of the bundle of an installed application, and refuses without one',
    Effect.fnUntraced(function* () {
        const path = yield* Path.Path;
        const root = yield* temporaryFolder({ 'Adobe Media Encoder.app/Contents/Resources/json/ScriptingAPIManifest.json': '[{ "name": "RenderJob", "properties": null, "methods": null }]' });
        const { index } = yield* MediaEncoderProduct.declarations({ url: yield* path.toFileUrl(path.join(root, 'Adobe Media Encoder.app/')) });
        assert.deepStrictEqual(index.classes, ['RenderJob']);
        assert.strictEqual((yield* Effect.flip(MediaEncoderProduct.declarations()))._tag, 'NoSuchElementError');
    }, Effect.provide(layer)),
);
