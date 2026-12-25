import { assert, describe, it } from '@effect/vitest';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { PdfDocument } from '@rasm/pdf/document';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option, Struct } from 'effect';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const visibility = Effect.fnUntraced(function* (document: PdfDocument) {
    const saved = yield* PdfDocument.open(yield* document.save());
    const { groups } = yield* OptionalContent.read(saved);
    return Object.fromEntries(groups.map(({ name, visible }) => [name, visible]));
});

// --- [FIXTURES] ------------------------------------------------------------------------

const writeLayers = Effect.gen(function* () {
    const document = yield* samplePdf({});
    const watermark = yield* OptionalContent.create(document, { name: 'Watermark' });
    const guides = yield* OptionalContent.create(document, { name: 'Guides', visible: false, intents: ['Design', 'View'] });
    return { document, watermark, guides };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('optional content', () => {
    it.effect(
        'writes new groups with their intents and first visibility',
        Effect.fnUntraced(function* () {
            const { document } = yield* writeLayers;
            const read = yield* readWithQpdf(document);
            assert.deepStrictEqual(
                [0, 1].map((index) => read('trailer', '/Root', '/OCProperties', '/OCGs', index)),
                [
                    { '/Type': '/OCG', '/Name': 'u:Watermark', '/Intent': ['/View'] },
                    { '/Type': '/OCG', '/Name': 'u:Guides', '/Intent': ['/Design', '/View'] },
                ],
            );
            assert.deepStrictEqual(yield* visibility(document), { Watermark: true, Guides: false });
        }),
    );

    it.effect(
        'saves the visibility set on a group',
        Effect.fnUntraced(function* () {
            const document = yield* PdfDocument.open(yield* (yield* writeLayers).document.save());
            const { groups } = yield* OptionalContent.read(document);
            yield* Effect.forEach(groups, (group) => OptionalContent.show(document, group, !group.visible));
            assert.deepStrictEqual(yield* visibility(document), { Watermark: false, Guides: true });
        }),
    );

    it.effect(
        'shows the groups a chosen configuration shows, the default one included',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('layers', (pdf) => {
                const [draft, final] = ['Draft', 'Final'].map((name) => pdf.addObject({ Type: 'OCG', Name: pdf.newString(name) }));
                pdf.getTrailer()
                    .get('Root')
                    .put('OCProperties', { OCGs: [draft, final], D: { OFF: [final] }, Configs: [{ OFF: [draft] }] });
            });
            const opened = yield* PdfDocument.open(yield* document.save());
            const visibilities = yield* Effect.forEach([1, 0], (configuration) =>
                OptionalContent.select(opened, configuration).pipe(
                    Effect.andThen(OptionalContent.read(opened)),
                    Effect.map(({ groups }) => groups.map(({ visible }) => visible)),
                ),
            );
            assert.deepStrictEqual(visibilities, [
                [false, true],
                [true, false],
            ]);
        }),
    );

    it.effect(
        'gives a configuration the order and the radio groups of the default one unless it states its own',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('layers', (pdf) => {
                const [day, night] = ['Day', 'Night'].map((name) => pdf.addObject({ Type: 'OCG', Name: pdf.newString(name) }));
                pdf.getTrailer()
                    .get('Root')
                    .put('OCProperties', { OCGs: [day, night], D: { Order: [day, night], RBGroups: [[day, night]] }, Configs: [{ Name: pdf.newString('Print') }, { Order: [night, day], RBGroups: [[night]] }] });
            });
            const { configurations } = yield* OptionalContent.read(document);
            assert.deepStrictEqual(
                configurations.map(({ order }) => order.filter(OptionalContent.Entry.guards.Group).map(({ group }) => [group.name, Option.getOrNull(group.radio)])),
                [
                    [
                        ['Day', 0],
                        ['Night', 0],
                    ],
                    [
                        ['Day', 0],
                        ['Night', 0],
                    ],
                    [
                        ['Night', 0],
                        ['Day', null],
                    ],
                ],
            );
        }),
    );

    it.effect(
        'flattens a document into one without groups that shows what they hid',
        Effect.fnUntraced(function* () {
            const { document, guides } = yield* writeLayers;
            yield* Annotation.stamp(document, [0], { content: Annotation.StampContent.cases.Text.make({ text: 'Guide', font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 72, width: 200, height: 60 }), group: guides.object });
            const hidden = yield* pageTexts(document);
            yield* OptionalContent.flatten(document);
            assert.deepStrictEqual([hidden, yield* pageTexts(document), (yield* readWithQpdf(document))('trailer', '/Root', '/OCProperties')], [[''], ['Guide'], undefined]);
        }),
    );

    it.effect(
        'finds nothing in a document without groups and refuses a group and a configuration it lacks',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const { groups, configurations } = yield* OptionalContent.read(document);
            const refusals = yield* Effect.all([Effect.flip(OptionalContent.select(document, 1)), Effect.flip(OptionalContent.show(document, { object: 1 }, false))]);
            assert.deepStrictEqual([groups, configurations, refusals.map(Struct.get('reason'))], [[], [], [{ _tag: 'Missing' }, { _tag: 'Missing' }]]);
        }),
    );

    it.effect(
        'reads labels, nested groups, locks, and radio sets from an order that holds itself',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('layers', (pdf) => {
                const text = (value: string) => pdf.newString(value);
                const [english, french, legal] = ['English', 'French', 'Legal'].map((name) => pdf.addObject({ Type: 'OCG', Name: text(name) }));
                const languages = pdf.addObject([text('Languages'), english, french]);
                languages.push(languages);
                pdf.getTrailer()
                    .get('Root')
                    .put('OCProperties', { OCGs: [english, french, legal], D: { Name: text('Default'), Creator: text('Publisher'), Order: [text('Heading'), languages, legal], Locked: [legal], RBGroups: [[english, french]] } });
            });
            const { configurations, groups } = yield* Effect.flatMap(document.save(), (bytes) => PdfDocument.open(bytes)).pipe(Effect.flatMap(OptionalContent.read));
            const [english, french, legal] = groups;
            assert.deepStrictEqual(
                groups.map(({ name, locked, radio }) => [name, locked, Option.getOrUndefined(radio)]),
                [
                    ['English', false, 0],
                    ['French', false, 0],
                    ['Legal', true, undefined],
                ],
            );
            assert.deepStrictEqual<unknown>(configurations, [
                {
                    name: Option.some('Default'),
                    creator: Option.some('Publisher'),
                    order: [
                        { _tag: 'Label', text: 'Heading' },
                        {
                            _tag: 'Order',
                            label: Option.some('Languages'),
                            entries: [
                                { _tag: 'Group', group: english },
                                { _tag: 'Group', group: french },
                            ],
                        },
                        { _tag: 'Group', group: legal },
                    ],
                },
            ]);
        }),
    );
});
