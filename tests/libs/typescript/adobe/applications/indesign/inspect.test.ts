import { assert } from '@effect/vitest';
import { inspect } from '@rasm/indesign/inspect';
import { Specifier } from '@rasm/object-model/specifier';
import { Effect, Option, Result } from 'effect';
import { FakeInDesign } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('inspect', (it) => {
    it.effect(
        'lists the asked slice of a collection with the named fields, and the size of the whole',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const swatches = ['Ink', 'Paper', 'Gold', 'Red'].map((name, index) => FakeInDesign.domObject('Swatch', `/document[0]/swatch[${index}]`, { name, label: `${name} label` }));
            Object.assign(app, { doScript: () => swatches });
            const inspected = yield* inspect(yield* Specifier.parse('/document[0]/swatch'), { fields: ['label'], offset: 1, limit: 2 });
            assert(inspected._tag === 'Items');
            assert.deepStrictEqual(
                [inspected.total, inspected.items.map(({ name, fields }) => [name, fields])],
                [
                    4,
                    [
                        [Option.some('Paper'), [{ name: 'label', value: Result.succeed('Paper label') }]],
                        [Option.some('Gold'), [{ name: 'label', value: Result.succeed('Gold label') }]],
                    ],
                ],
            );
        }),
    );

    it.effect(
        'lists a collection holding one member as a list, not as that member',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { doScript: () => [FakeInDesign.domObject('Swatch', '/document[0]/swatch[0]', { name: 'Ink' })] });
            assert.include(yield* inspect(yield* Specifier.parse('/document[0]/swatch')), { _tag: 'Items', total: 1 });
        }),
    );

    it.effect(
        'answers the fields of one object beside its view, a refused field as its failure and a collection by its size',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const layer = FakeInDesign.domObject('Layer', '/document[0]/layer[0]', {
                name: 'Art',
                index: 0,
                visible: true,
                locked: false,
                printable: true,
                ignoreWrap: false,
                layerColor: 'LIGHT_BLUE',
                pageItems: { constructorName: 'PageItems', length: 3, everyItem: () => ({ toSpecifier: () => '/document[0]/layer[0]/pageItem' }) },
                get label(): string {
                    throw new Error('no label');
                },
            });
            Object.assign(app, { doScript: () => layer });
            const inspected = yield* inspect(yield* Specifier.parse('/document[0]/layer[0]'), { fields: ['pageItems', 'label'] });
            assert(inspected._tag === 'Object');
            assert.deepInclude(Option.getOrThrow(inspected.view), { _tag: 'Layer', locked: false, layerColor: 'LIGHT_BLUE' });
            assert.deepStrictEqual(inspected.collections, [{ name: 'pageItems', type: 'PageItems', specifier: Option.some('/document[0]/layer[0]/pageItem'), length: 3 }]);
            assert.deepStrictEqual(
                inspected.fields.map(({ name, value }) => [name, Result.isFailure(value)]),
                [['label', true]],
            );
        }),
    );
});
