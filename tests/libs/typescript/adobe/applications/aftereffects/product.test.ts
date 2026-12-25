import { assert, describe, it } from '@effect/vitest';
import { AfterEffectsProduct } from '@rasm/aftereffects/product.node';
import { Declaration } from '@rasm/object-model/declaration';
import { Array, Effect, Option, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('AfterEffectsProduct', () => {
    it.effect(
        "states a class as its page in Adobe's reference does: access, version and prose of a property, and each parameter of a method",
        Effect.fnUntraced(function* () {
            const { declaration } = yield* AfterEffectsProduct.declarations();
            const { fields, methods } = yield* Effect.filterOrFail(declaration('CompItem'), Declaration.guards.Class);
            assert.deepStrictEqual(fields.filter(({ name }) => ['activeCamera', 'bgColor'].includes(name)).map(Struct.pick(['name', 'type', 'readonly', 'version', 'description'])), [
                { name: 'activeCamera', type: Option.some('CameraLayer | null'), readonly: true, version: Option.some('27.0'), description: Option.some('The active camera, which is the front-most camera layer that is enabled. The value is null if the composition contains no enabled camera layers.') },
                { name: 'bgColor', type: Option.some('number[]'), readonly: false, version: Option.some('27.0'), description: Option.some('The background color of the composition. The three array values specify the red, green, and blue components of the color.') },
            ]);
            const template = yield* Effect.fromOption(Array.findFirst(methods, ({ name }) => name === 'exportAsMotionGraphicsTemplate'));
            assert.deepStrictEqual([template.type, template.version, Option.map(template.description, (prose) => prose.split('.')[0])], [Option.some('boolean'), Option.some('27.0'), Option.some('Exports the composition as a Motion Graphics template')]);
            assert.deepStrictEqual(template.parameters.map(Struct.pick(['name', 'type', 'description'])), [
                { name: 'overwrite_existing_file', type: Option.some('boolean'), description: Option.some('Whether to overwrite an existing file of the same name.') },
                { name: 'destination_path', type: Option.some('string'), description: Option.some('Optional. Path to the folder where the file will be saved.') },
            ]);
        }),
    );

    it.effect('leaves out the overview page, which documents no property and no method', () => Effect.map(AfterEffectsProduct.declarations(), ({ index }) => assert.deepStrictEqual([index.classes.includes('AVLayer'), index.classes.some((name) => name.startsWith('After Effects'))], [true, false])));
});
