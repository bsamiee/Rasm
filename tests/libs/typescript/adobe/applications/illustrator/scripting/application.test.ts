import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Illustrator } from '@rasm/illustrator/scripting/application';
import { Specifier } from '@rasm/object-model/specifier';
import { Array, Effect, Option, Struct } from 'effect';
import { FakeIllustrator, illustratorTestLayer } from '#/fake-illustrator';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(illustratorTestLayer, { buildPerTest: true })('Illustrator', (it) => {
    it.effect(
        'resolves documents by path, artboards and layers by index, and page items by UUID',
        Effect.fnUntraced(function* () {
            const [{ containment }, { documents }] = yield* Effect.all([Illustrator, FakeIllustrator]);
            const resolved = yield* Effect.forEach(['/document[@fullName="/art/B.ai"]', '/document[0]/artboard[1]', '/document[1]/layer[1]', '/document[1]/pageItem[@uuid="item-b"]'], (path) => Specifier.parse(path).pipe(Effect.flatMap(containment.resolve)));
            assert.deepStrictEqual<readonly unknown[]>(resolved, [documents[1], documents[0].artboards[1], documents[1].layers[1], documents[1].pageItems[0]]);
        }),
    );

    it.effect(
        'references a page item by UUID inside its document path',
        Effect.fnUntraced(function* () {
            const [{ containment }, { documents }] = yield* Effect.all([Illustrator, FakeIllustrator]);
            assertSome(Option.map(containment.reference(yield* Effect.fromOption(Array.head(documents[1].pageItems))), Struct.get('specifier')), '/document[@fullName="/art/B.ai"]/pageItem[@uuid="item-b"]');
        }),
    );

    it.effect(
        'finds a page item in its own document alone',
        Effect.fnUntraced(function* () {
            const { containment } = yield* Illustrator;
            const target = yield* Specifier.parse('/document[0]/pageItem[@uuid="item-b"]');
            const failed = yield* Effect.flip(containment.resolve(target));
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', 'pageItem', Option.some(target.path)]);
        }),
    );

    it.effect(
        'hides alerts until the scope that suppressed them fails',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeIllustrator;
            const suppressed = yield* Illustrator.suppressDialogs.pipe(Effect.andThen(Effect.failSync(() => app.userInteractionLevel)), Effect.scoped, Effect.flip);
            assert.deepStrictEqual([suppressed, app.userInteractionLevel], ['silent', 'interactive']);
        }),
    );
});
