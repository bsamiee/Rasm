import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Document } from '@rasm/pdf/document';
import { Cause, Effect, Option } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const visibility = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.flatMap((document) => OptionalContent.groups(document)),
        Effect.map((groups) => groups.map(({ name, visible }) => [name, visible])),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const layered = Effect.gen(function* () {
    const document = yield* Document.open(yield* samplePdf({}));
    yield* OptionalContent.create(document, { name: 'Watermark', visible: true, intent: 'View' });
    yield* OptionalContent.create(document, { name: 'Guides', visible: false, intent: 'Design' });
    return document;
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('optional content', () => {
    it.effect(
        'writes new groups with their first visibility',
        Effect.fnUntraced(function* () {
            const bytes = yield* Document.save(yield* layered);
            const read = yield* qpdf(bytes);
            const groups = ['trailer', '/Root', '/OCProperties', '/OCGs'] as const;
            assert.deepStrictEqual(
                [0, 1].map((index) => read(...groups, index)),
                [
                    { '/Type': '/OCG', '/Name': 'u:Watermark', '/Intent': '/View' },
                    { '/Type': '/OCG', '/Name': 'u:Guides', '/Intent': '/Design' },
                ],
            );
            assert.deepStrictEqual(yield* visibility(bytes), [
                ['Watermark', true],
                ['Guides', false],
            ]);
        }),
    );

    it.effect(
        'saves the visibility set on a group',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* Document.save(yield* layered));
            yield* OptionalContent.setVisible(document, 0, false);
            yield* OptionalContent.setVisible(document, 1, true);
            assert.deepStrictEqual(yield* visibility(yield* Document.save(document)), [
                ['Watermark', false],
                ['Guides', true],
            ]);
        }),
    );

    it.effect(
        'flattens a document into one without groups',
        Effect.fnUntraced(function* () {
            const document = yield* layered;
            assert.deepStrictEqual(yield* OptionalContent.flatten(document), { groups: 2 });
            assert.isUndefined((yield* qpdf(yield* Document.save(document)))('trailer', '/Root', '/OCProperties'));
        }),
    );

    it.effect(
        'lists nothing and refuses every index in a document without groups',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            assert.deepStrictEqual(yield* Effect.all([OptionalContent.groups(document), OptionalContent.configurations(document)]), [[], []]);
            const refusals = yield* Effect.all([Effect.flip(OptionalContent.select(document, 0)), Effect.flip(OptionalContent.panel(document, 0)), Effect.flip(OptionalContent.setVisible(document, 0, false))]);
            assert.isTrue(refusals.every(Cause.isNoSuchElementError));
        }),
    );

    it.effect(
        'reads labels, nested groups, locks, and radio sets from an order that holds itself',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const text = (value: string) => document.newString(value);
            const english = document.addObject({ Type: 'OCG', Name: text('English') });
            const french = document.addObject({ Type: 'OCG', Name: text('French') });
            const legal = document.addObject({ Type: 'OCG', Name: text('Legal') });
            const languages = document.addObject([text('Languages'), english, french]);
            languages.push(languages);
            document
                .getTrailer()
                .get('Root')
                .put('OCProperties', { OCGs: [english, french, legal], D: { Name: text('Default'), Creator: text('Publisher'), Order: [text('Heading'), languages, legal], Locked: [legal], RBGroups: [[english, french]] } });
            const reopened = yield* Document.open(yield* Document.save(document));
            const [configuration] = yield* OptionalContent.configurations(reopened);
            assertSome(
                Option.flatMap(Option.fromUndefinedOr(configuration), ({ name, creator }) => Option.all([name, creator])),
                ['Default', 'Publisher'],
            );
            assert.deepStrictEqual(yield* OptionalContent.panel(reopened, 0), [
                OptionalContent.Entry.cases.Label.make({ text: 'Heading' }),
                OptionalContent.Entry.cases.Nested.make({ label: Option.some('Languages'), entries: [OptionalContent.Entry.cases.Group.make({ index: 0, locked: false, radio: Option.some(0) }), OptionalContent.Entry.cases.Group.make({ index: 1, locked: false, radio: Option.some(0) })] }),
                OptionalContent.Entry.cases.Group.make({ index: 2, locked: true, radio: Option.none() }),
            ]);
        }),
    );
});
