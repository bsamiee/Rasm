import { assert, describe, it } from '@effect/vitest';
import { Illustrator } from '@rasm/illustrator/scripting/application';
import { SearchError } from '@rasm/search/errors';
import { Effect, Option } from 'effect';
import { Host } from '#/fake-application';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Illustrator, () => {
    it.effect(
        'resolves documents by path, their artboards and layers by index, and page items by UUID',
        Effect.fnUntraced(function* () {
            const {
                documents: [first, second],
            } = yield* Host.hosted();
            yield* Illustrator.use(({ containment }) =>
                Effect.gen(function* () {
                    const targets = [
                        { path: '/document[@fullName="/art/B.ai"]', found: second },
                        { path: '/document[0]/artboard[1]', found: first.artboards[1] },
                        { path: '/document[1]/layer[1]', found: second.layers[1] },
                        { path: '/document[1]/pageItem[@uuid="item-b"]', found: second.pageItems[0] },
                    ];
                    yield* Effect.forEach(
                        targets,
                        Effect.fnUntraced(function* ({ path, found }) {
                            assert.strictEqual(yield* containment.resolve(yield* Host.requested(path)), found);
                        }),
                        { discard: true },
                    );
                    const pageItem = yield* containment.resolve(yield* Host.requested('/document[1]/pageItem[@uuid="item-b"]'));
                    const reference = containment.reference(pageItem);
                    assert.strictEqual(Option.map(reference, (held) => held.specifier).pipe(Option.getOrThrow), '/document[@fullName="/art/B.ai"]/pageItem[@uuid="item-b"]');
                }),
            ).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make));
        }),
    );

    it.effect(
        'does not resolve a page item through a document it is not in',
        Effect.fnUntraced(function* () {
            yield* Host.hosted();
            const target = '/document[0]/pageItem[@uuid="item-b"]';
            const specifier = yield* Host.requested(target);
            const error = yield* Effect.flip(Illustrator.use(({ containment }) => containment.resolve(specifier)).pipe(Effect.provideServiceEffect(Illustrator, Illustrator.make)));
            assert.instanceOf(error, SearchError);
            assert.deepStrictEqual([error.reason._tag, error.subject, error.query], ['Missing', 'pageItem', Option.some(target)]);
        }),
    );
});
