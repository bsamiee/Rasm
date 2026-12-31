import { assert, it } from '@effect/vitest';
import { Portfolio } from '@rasm/portfolio/model/portfolio';
import { Option, Result, Schema, SchemaIssue } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const drawing = { id: '6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', kind: 'image', name: 'section.png', mime: 'image/png', size: 2048, width: 1600, height: 1000, renditions: [{ width: 320, size: 256, mime: 'image/jpeg' }] } as const;

const set = {
    id: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d',
    kind: 'pdf',
    name: 'set.pdf',
    mime: 'application/pdf',
    size: 4096,
    pages: [
        { width: 842, height: 595, label: 'A-101' },
        { width: 800, height: 600 },
    ],
} as const;

const film = { id: 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e', kind: 'video', name: 'walk.mp4', mime: 'video/mp4', size: 8192, width: 1920, height: 1080 } as const;
const assets = { [drawing.id]: drawing, [set.id]: set, [film.id]: film };

const TrimmedText = Schema.optionalKey(Schema.String.check(Schema.isPattern(/^\S(?:.*\S)?$/v)));
const Percent = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 100 }));
const texts = { caption: TrimmedText, alt: TrimmedText, description: TrimmedText };

const StoredPlacement = Schema.Union([
    Schema.Struct({ ...texts, kind: Schema.Literal('image'), assetId: Schema.Literal(drawing.id), role: Schema.Literal('drawing') }),
    Schema.Struct({ ...texts, kind: Schema.Literal('image'), assetId: Schema.Literal(drawing.id), role: Schema.Literal('photograph'), framing: Schema.Union([Schema.Struct({ mode: Schema.Literal('contain') }), Schema.Struct({ mode: Schema.Literal('cover'), x: Percent, y: Percent })]) }),
    Schema.Struct({ ...texts, kind: Schema.Literal('pdf'), assetId: Schema.Literal(set.id), page: Schema.Literals([1, 2]) }),
    Schema.Struct({ ...texts, kind: Schema.Literal('video'), assetId: Schema.Literal(film.id), poster: Schema.optionalKey(Schema.Struct({ assetId: Schema.Literal(drawing.id) })) }),
]);

const uuid = (index: number) => `7f1c2a4e-3b5d-4c6e-8f90-${index.toString(16).padStart(12, '0')}`;
const issues = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('opens every stored document and stores it as it was', { hero: StoredPlacement, compositions: Schema.Array(Schema.Union([Schema.Tuple([StoredPlacement]), Schema.Tuple([StoredPlacement, StoredPlacement])])) }, ({ hero, compositions }) => {
    const document = { portfolio: { name: 'Studio Rasm', hero, entries: [{ id: uuid(0), kind: 'project', cover: hero, compositions: compositions.map((items, index) => ({ id: uuid(index), items, scale: 'full', align: 'center' })) }] }, assets };
    assert.deepStrictEqual(Schema.encodeSync(Portfolio.Document)(Schema.decodeSync(Portfolio.Document)(document)), document);
});

it('leaves out blank text and trims both ends as it reads and as it stores', () => {
    const id = Portfolio.Entry.fields.id.make(uuid(0));
    const fields = { name: ' Studio Rasm ', introduction: '\n\t', entries: [{ id, kind: 'study', title: ' Timber  Joints ', location: '\u00A0' }] } as const;
    const expected = { name: 'Studio Rasm', entries: [{ id, kind: 'study', title: 'Timber  Joints', compositions: [] }] } as const;
    assert.deepStrictEqual(Schema.decodeSync(Portfolio.Document)({ portfolio: fields, assets: {} }).portfolio, expected);
    assert.deepStrictEqual(Schema.encodeSync(Portfolio)(Portfolio.make({ ...fields, entries: fields.entries.map((entry) => Portfolio.Entry.make(entry)) })), expected);
});

it.each([
    { broken: 'a file the library lacks', portfolio: { hero: { kind: 'image', assetId: uuid(9), role: 'drawing' } }, path: ['portfolio', 'hero', 'asset'], message: `File ${uuid(9)} missing from library` },
    { broken: 'a file of another kind', portfolio: { hero: { kind: 'video', assetId: set.id } }, path: ['portfolio', 'hero', 'asset'], message: 'set.pdf is pdf, placement needs video' },
    { broken: 'a sheet past the last', portfolio: { hero: { kind: 'pdf', assetId: set.id, page: 3 } }, path: ['portfolio', 'hero'], message: 'set.pdf sheet 3 is outside 1–2' },
    {
        broken: 'an entry twice',
        portfolio: {
            entries: [
                { id: uuid(0), kind: 'project' },
                { id: uuid(0), kind: 'study' },
            ],
        },
        path: ['portfolio', 'entries'],
        message: `IDs repeat: ${uuid(0)}`,
    },
])('refuses $broken and names its place', ({ portfolio, path, message }) => {
    const failure = Result.getFailure(Schema.decodeResult(Portfolio.Document)({ portfolio, assets }));
    assert.deepStrictEqual(
        Option.toArray(failure).flatMap(({ issue }) => issues(issue).issues),
        [{ path, message }],
    );
});
