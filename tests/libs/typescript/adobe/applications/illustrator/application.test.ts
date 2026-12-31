import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Illustrator } from '@rasm/illustrator/application';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { illustratorContract } from '@rasm/testing-adobe/contracts/illustrator';
import { fakeHostObject } from '@rasm/testing-adobe/fake-host-object';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Path, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeIllustrator } from '#/fake-illustrator';

// --- [FIXTURES] ------------------------------------------------------------------------

const OUTPUT_FILE = fakeHostObject<File>({ nativePath: '/tmp/preview.png' });

// --- [TESTS] ---------------------------------------------------------------------------

FakeIllustrator.suite('Illustrator', (it) => {
    // --- [OBJECTS]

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
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', 'pageItem', target.path]);
        }),
    );

    it.effect.each([
        { target: '/document[0]/artboard[1]', documentIndex: 0 },
        { target: '/document[1]/pageItem[@uuid="item-b"]', documentIndex: 1 },
        { target: '/document[@fullName="/art/B.ai"]', documentIndex: 1 },
    ])(
        'resolves the document $target belongs to',
        Effect.fnUntraced(function* ({ target, documentIndex }) {
            const { documents } = yield* FakeIllustrator;
            assert.strictEqual<unknown>(yield* Effect.flatMap(Specifier.parse(target), Illustrator.resolveDocument), documents[documentIndex]);
        }),
    );

    it.effect.each([
        { target: '/textFont[0]', subject: 'textFont' },
        { target: '/', subject: 'document' },
    ])(
        'refuses $target, which belongs to no document',
        Effect.fnUntraced(function* ({ target, subject }) {
            const failed = yield* Effect.flatMap(Specifier.parse(target), Illustrator.resolveDocument).pipe(Effect.flip);
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.query], ['Missing', subject, target]);
        }),
    );

    // --- [HOST]

    it.effect('names its bundle by the address its installation has', () =>
        Illustrator.bundle.pipe(
            Effect.provide(Path.layer),
            Effect.map(({ href }) => assert.strictEqual(href, 'file:///Applications/Illustrator/Adobe%20Illustrator.app/')),
        ),
    );

    // --- [EXECUTION]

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
        { target: '/document[0]', options: {}, captured: { document: '/art/A.ai', bounds: [51, 180, 170, 40], options: { resolution: 72, transparency: true, antiAliasing: true } } },
        { target: '/document[0]/artboard[1]', options: { resolution: 144, antiAliasing: false }, captured: { document: '/art/A.ai', bounds: [11, 230, 510, 25], options: { resolution: 144, transparency: true, antiAliasing: false } } },
        {
            target: '/document[1]/pageItem[@uuid="item-b"]',
            options: { transparency: false, matte: true, matteColor: { red: 255, green: 0, blue: 0 } },
            captured: { document: '/art/B.ai', bounds: [-20, 65, 25, -10], options: { resolution: 72, transparency: false, antiAliasing: true, matte: true, matteColor: { red: 255, green: 0, blue: 0 } } },
        },
    ])(
        'captures the bounds of $target from its document with $options',
        Effect.fnUntraced(function* ({ target, options, captured }) {
            const { documents } = yield* FakeIllustrator;
            yield* Illustrator.render(yield* Specifier.parse(target), OUTPUT_FILE, options);
            const captures = Array.flatMap(documents, ({ fullName, imageCapture }) => imageCapture.mock.calls.map(([file, bounds, captureOptions]) => ({ file, captured: { document: fullName, bounds, options: captureOptions } })));
            assert.deepStrictEqual<readonly unknown[]>(captures, [{ file: OUTPUT_FILE, captured }]);
        }),
    );

    it.effect(
        'refuses a layer, which has no bounds of its own',
        Effect.fnUntraced(function* () {
            const { documents } = yield* FakeIllustrator;
            const target = yield* Specifier.parse('/document[0]/layer[0]');
            const failed = yield* Effect.flip(Illustrator.render(target, OUTPUT_FILE));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.query], ['Missing', target.path]);
            assert.isEmpty(documents.flatMap(({ imageCapture }) => imageCapture.mock.calls));
        }),
    );

    // --- [TOOLS]

    it.effect(
        'names the tool the application would not select',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeIllustrator;
            vi.spyOn(app, 'selectTool').mockImplementation(() => {
                throw new Error('no such tool');
            });
            const failed = yield* Illustrator.selectTool('Adobe Missing Tool').pipe(Effect.asVoid, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
            assert.include(failed.subject, 'Adobe Missing Tool');
        }),
    );
});

illustratorContract.onFake(FakeIllustrator.layer, { execute: Illustrator.execute, state: FakeIllustrator.useSync(({ documents: [, document] }) => ({ document: document.fullName, item: 'item-b' })) });
