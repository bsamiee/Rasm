import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Illustrator } from '@rasm/illustrator/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { hostValue } from '@rasm/testing-adobe/host-value';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeIllustrator } from '#/fake-illustrator';

// --- [FIXTURES] ------------------------------------------------------------------------

const WRITTEN = hostValue<File>({ nativePath: '/tmp/preview.png' });

// --- [TESTS] ---------------------------------------------------------------------------

FakeIllustrator.suite('Illustrator', (it) => {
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

    // --- [RENDERS]

    it.effect.each([
        { target: '/document[0]/artboard[1]', captured: ['/art/A.ai', [11, 230, 510, 25]] },
        { target: '/document[1]/pageItem[@uuid="item-b"]', captured: ['/art/B.ai', [-20, 65, 25, -10]] },
    ])(
        'captures the bounds of $target from its document into the file',
        Effect.fnUntraced(function* ({ target, captured }) {
            const { documents } = yield* FakeIllustrator;
            yield* Illustrator.render(yield* Specifier.parse(target), WRITTEN);
            const captures = Array.flatMap(documents, ({ fullName, imageCapture }) => imageCapture.mock.calls.map(([file, bounds, options]) => ({ file, captured: [fullName, bounds], options })));
            assert.deepStrictEqual(captures, [{ file: WRITTEN, captured, options: { resolution: 72, transparency: true, antiAliasing: true } }]);
        }),
    );

    it.effect(
        'refuses a document, which has no bounds of its own',
        Effect.fnUntraced(function* () {
            const { documents } = yield* FakeIllustrator;
            const target = yield* Specifier.parse('/document[0]');
            const failed = yield* Effect.flip(Illustrator.render(target, WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.query], ['Missing', Option.some(target.path)]);
            assert.deepStrictEqual(
                documents.flatMap(({ imageCapture }) => imageCapture.mock.calls),
                [],
            );
        }),
    );

    // --- [TOOLS]

    it.effect(
        'refuses an empty tool name from the application',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeIllustrator;
            app.selectedTool = '';
            assert.instanceOf(yield* Effect.flip(Illustrator.toolbar.current), Schema.SchemaError);
        }),
    );

    it.effect(
        'names the tool the application would not select',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeIllustrator;
            vi.spyOn(app, 'selectTool').mockImplementation(() => {
                throw new Error('no such tool');
            });
            const failed = yield* Illustrator.toolbar.select('Adobe Missing Tool').pipe(Effect.asVoid, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.include(failed.subject, 'Adobe Missing Tool');
        }),
    );
});
