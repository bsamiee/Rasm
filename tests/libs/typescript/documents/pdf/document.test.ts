import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { PdfDocument } from '@rasm/pdf/document';
import type { PdfError } from '@rasm/pdf/errors';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { Destination } from '@rasm/pdf/interactive/destination';
import { FormField } from '@rasm/pdf/interactive/form-field';
import { Link } from '@rasm/pdf/interactive/link';
import { OutlineItem } from '@rasm/pdf/interactive/outline-item';
import { Attachment } from '@rasm/pdf/interchange/attachment';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { StructureElement } from '@rasm/pdf/interchange/structure-element';
import { Box } from '@rasm/vector/primitives/box';
import { Arbitrary, Array, Bytes, Chunk, Effect, Formatter, Logger, MutableRef, Option, Schema, type Scope, Stream, Struct } from 'effect';
import type { PDFObject } from 'mupdf';
import { MIMEType } from 'whatwg-mimetype';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const embeddedPrograms = (document: PdfDocument) =>
    document.use('font programs', (pdf) =>
        Array.makeBy(pdf.countObjects() - 1, (index) => pdf.newIndirect(index + 1))
            .filter((object) => object.isDictionary() && object.get('Type').asName() === 'FontDescriptor')
            .flatMap((descriptor) => ['FontFile', 'FontFile2', 'FontFile3'].map((key) => descriptor.get(key)).filter((object) => object.isStream()))
            .map((program) => program.readStream().asUint8Array().slice()),
    );

const outcome = (opening: ReturnType<typeof PdfDocument.open>): Effect.Effect<PdfError['reason'] | number, never, Scope.Scope> => Effect.match(opening, { onFailure: ({ reason }) => reason, onSuccess: ({ indices }) => indices.length });

// --- [FIXTURES] ------------------------------------------------------------------------

const PASSWORDS = { userPassword: 'user', ownerPassword: 'owner' };
const WITHHELD = { ...PASSWORDS, permissions: new Set(PdfDocument.Permission.literals.filter((permission) => permission !== 'edit')) };

const locked = (protection: Exclude<NonNullable<Parameters<PdfDocument['save']>[0]>['protection'], undefined>, ...lines: readonly string[]) => Effect.flatMap(samplePdf(...lines.map((line) => ({ lines: [line] }))), (document) => document.save({ protection }));

const writeLayers = Effect.fnUntraced(function* (name: string, configure: (shown: PDFObject, hidden: PDFObject) => object) {
    const document = yield* samplePdf({ lines: [name] });
    yield* document.use('layers', (pdf) => {
        const shown = pdf.addObject({ Type: 'OCG', Name: pdf.newString(`${name} shown`) });
        const hidden = pdf.addObject({ Type: 'OCG', Name: pdf.newString(`${name} hidden`) });
        pdf.getTrailer()
            .get('Root')
            .put('OCProperties', { OCGs: [shown, hidden], ...configure(shown, hidden) });
    });
    return document;
});

const WIDTHS = Array.make(100, 200, 300);

const unsigned = Effect.flatMap(samplePdf(...WIDTHS.map((width) => ({ width }))), (document) => document.save());

const untitled = Effect.tap(PdfDocument.create, (document) => Effect.forEach(WIDTHS, (width) => document.insert({ width, height: 100 })));

const SOURCES: Readonly<Record<'created' | 'untitled' | 'plain' | 'encrypted' | 'append-only', { readonly bytes: Effect.Effect<Uint8Array, PdfError, Scope.Scope>; readonly password?: string; readonly isAppendOnly?: boolean }>> = {
    created: { bytes: Effect.succeed(new Uint8Array()) },
    untitled: { bytes: Effect.flatMap(untitled, (document) => document.bytes) },
    plain: { bytes: unsigned },
    encrypted: {
        bytes: Effect.flatMap(
            Effect.flatMap(unsigned, (bytes) => PdfDocument.open(bytes)),
            (document) => document.save({ protection: PASSWORDS }),
        ),
        password: PASSWORDS.ownerPassword,
    },
    'append-only': {
        bytes: Effect.flatMap(
            Effect.flatMap(unsigned, (bytes) => PdfDocument.open(bytes)),
            (document) =>
                Effect.andThen(
                    document.use('form', (pdf) => {
                        pdf.getTrailer().get('Root').put('AcroForm', { Fields: [], SigFlags: 3 });
                    }),
                    document.bytes,
                ),
        ),
        isAppendOnly: true,
    },
};

const Step = Schema.TaggedUnion({
    Insert: { width: Schema.Literals([400, 500]) },
    Turn: { page: Schema.Natural },
    Arrange: { order: Schema.NonEmptyArray(Schema.Natural).check(Schema.isMaxLength(5)) },
    Name: { title: Schema.Literals(['Plan', 'Schnitt', 'نقشه']) },
    Write: { member: Schema.Literals(['bytes', 'save']) },
    Reopen: {},
});

const reviewed = Effect.fnUntraced(function* (name: string) {
    const document = yield* samplePdf(...['First', 'Second', 'Third'].map((line) => ({ lines: [`${name} ${line}`] })));
    const at = Box.make({ x: 72, y: 300, width: 100, height: 24 });
    const to = (page: number) => Destination.cases.Internal.make({ page, view: Destination.View.cases.Fit.make({}) });
    yield* FormField.create(
        document,
        Array.map(Array.make('total', 'note', 'sum'), (field, page) => FormField.Definition.Text({ name: field, widgets: [{ page, bounds: at }] })),
    );
    yield* FormField.fill(document, { total: `${name} total`, note: `${name} note`, sum: `${name} sum` });
    yield* Effect.forEach(document.indices, (index) =>
        Effect.scoped(
            Effect.flatMap(document.page(index), (page) =>
                Effect.andThen(
                    page.paint(() => `/${name}-drawing-${index} MP`).pipe(Effect.andThen(Annotation.add(page, Annotation.cases.Text.make({ rect: Box.make({ x: 20, y: 20, width: 20, height: 20 }), contents: `${name} comment ${index}` })))),
                    Link.add(page, { bounds: Box.make({ x: 72, y: 400, width: 100, height: 20 }), destination: to(index) }),
                ),
            ),
        ),
    );
    yield* OutlineItem.write(document, [
        OutlineItem.make({ title: `${name} plans`, destination: to(0), open: true, children: [OutlineItem.make({ title: `${name} level 1`, destination: to(1), open: false, children: [] })] }),
        OutlineItem.make({ title: `${name} details`, destination: to(2), open: false, children: [] }),
    ]);
    yield* document.setPageLabels([
        { startPage: 0, style: 'RomanLower', startValue: 3 },
        { startPage: 1, style: 'Decimal', prefix: 'A-', startValue: 5 },
    ]);
    const marked = (page: number) => StructureElement.Content.make({ page, mcid: 0, stream: Option.none() });
    yield* StructureElement.write(document, [StructureElement.of('Document', [StructureElement.of('P', [marked(0)], { id: Option.some('lead') }), StructureElement.of('Sect', [StructureElement.of('P', [marked(1)]), StructureElement.of('P', [marked(2)])])])]);
    yield* Attachment.add(document, { name: 'data.csv', mime: new MIMEType('text/csv'), bytes: new TextEncoder().encode(name) });
    yield* OptionalContent.create(document, { name: `${name} shown` });
    yield* OptionalContent.create(document, { name: `${name} hidden`, visible: false });
    return document;
});

const review = Effect.fnUntraced(function* (given: PdfDocument) {
    const document = yield* PdfDocument.open(yield* given.save());
    yield* readWithQpdf(document);
    const attachments = yield* Attachment.list(document);
    const pages = yield* Stream.runCollect(
        document.pages(
            Effect.fnUntraced(function* (page) {
                const { text } = yield* TextLayout.of(page);
                const comments = yield* Annotation.list(page);
                const links = yield* Link.list(page);
                return { label: page.label, text: text.split(/\n+/v).filter(Boolean), comments: comments.filter(Annotation.guards.Text).map(({ contents }) => contents), links: links.map(({ destination }) => destination) };
            }),
        ),
    );
    return {
        pages,
        fields: (yield* FormField.list(document)).map((field) => (FormField.guards.Text(field) ? [field.name, field.value, ...field.widgets.map(({ page }) => page)] : field)),
        outline: yield* OutlineItem.read(document),
        tags: yield* StructureElement.read(document),
        files: yield* Effect.forEach(attachments, ({ name }) => Effect.map(Attachment.read(document, name), (bytes) => [name, new TextDecoder().decode(bytes)])),
        layers: (yield* OptionalContent.read(document)).groups.map(({ name, visible }) => [name, visible]),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('opening', () => {
    it.effect(
        'admits either password and tells a missing one from a wrong one',
        Effect.fnUntraced(function* () {
            const bytes = yield* locked(PASSWORDS, 'Page');
            const blank = yield* locked({ ownerPassword: 'owner' }, 'Page');
            const unprotected = yield* (yield* samplePdf({})).save();
            const attempts = [[bytes, 'user'], [bytes, 'owner'], [bytes, 'wrong'], [bytes], [blank], [blank, 'wrong'], [unprotected], [unprotected, 'wrong']] as const;
            const outcomes = yield* Effect.forEach(attempts, ([source, password]) => outcome(PdfDocument.open(source, password === undefined ? {} : { password })));
            assert.deepStrictEqual(outcomes, [1, 1, { _tag: 'PasswordRejected' }, { _tag: 'PasswordRequired' }, 1, 1, 1, 1]);
        }),
    );

    it.effect(
        'writes a file opened with a password it did not ask for',
        Effect.fnUntraced(function* () {
            const document = yield* PdfDocument.open(yield* locked({ ownerPassword: 'owner' }, 'Page'), { password: 'wrong' });
            yield* Effect.flatMap(document.page(0), (page) => page.rotate(90));
            const written = yield* Effect.all([document.bytes, document.save({ linearize: true })]);
            const angles = yield* Effect.forEach(written, (bytes) => Effect.map(readWithQpdf(bytes), (read) => read('pages', 0, 'object', '/Rotate')));
            assert.deepStrictEqual(angles, [90, 90]);
        }),
    );

    it.effect(
        'draws a source on pages of the size asked for and names why it refuses one',
        Effect.fnUntraced(function* () {
            const markup = { bytes: new TextEncoder().encode('<p>Chapter</p>'), mime: 'text/html', layout: { width: 200, height: 300, em: 12 } };
            const sheet = { bytes: yield* (yield* samplePdf({ width: 200, height: 100 })).save() };
            const page = { width: 300, height: 400 };
            const sizes = yield* Effect.forEach([markup, { ...markup, page }, sheet, { ...sheet, page }], ({ bytes, ...options }) => Effect.flatMap(PdfDocument.open(bytes, options), (document) => Effect.map(readWithQpdf(document), (read) => read('pages', 0, 'object', '/MediaBox'))));
            const refusals = yield* Effect.forEach(
                [{ bytes: markup.bytes }, { bytes: Uint8Array.of(1), mime: 'application/x-unknown' }, { bytes: Uint8Array.of(0x89, 0x50, 0, 0), mime: 'image/png' }, { bytes: new TextEncoder().encode('%PDF-bad') }, { ...sheet, layout: markup.layout }, { ...sheet, style: { publisher: false } }],
                ({ bytes, ...options }) => outcome(PdfDocument.open(bytes, options)),
            );
            assert.deepStrictEqual(sizes, [
                [0, 0, 200, 300],
                [0, 0, 300, 400],
                [0, 0, 200, 100],
                [0, 0, 300, 400],
            ]);
            assert.deepStrictEqual(refusals, [{ _tag: 'Malformed' }, { _tag: 'Unsupported', engine: 'mupdf' }, { _tag: 'Malformed' }, { _tag: 'Malformed' }, { _tag: 'Invalid' }, { _tag: 'Invalid' }]);
        }),
    );

    it.effect(
        'warns the logger of a repair it made, and names in its error what the engine said of a file it refused',
        Effect.fnUntraced(function* () {
            const logged = MutableRef.make(Chunk.empty<string>());
            const logger = Logger.make(({ logLevel, message }) => {
                MutableRef.update(logged, Chunk.append(`${logLevel} ${Formatter.format(message)}`));
            });
            const bytes = yield* (yield* samplePdf({}, {})).save();
            const pages = yield* outcome(PdfDocument.open(bytes.subarray(0, -40))).pipe(Effect.provide(Logger.layer([logger])));
            const { cause } = yield* Effect.flip(PdfDocument.open(new TextEncoder().encode('no document')));
            const lines = Chunk.toReadonlyArray(MutableRef.get(logged));
            assert.strictEqual(pages, 2);
            assert.isTrue(lines.some((line) => line.startsWith('Warn') && line.includes('repairing PDF document')));
            assertInstanceOf(cause, Error);
            assert.include(cause.message, 'cannot find version marker');
        }),
    );

    it.effect(
        'holds pages at whole indices inside it alone',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({}, {});
            const empty = yield* PdfDocument.create;
            const held = yield* Effect.forEach([0, 1, -1, 2, 0.5, Number.NaN], (index) => Effect.isSuccess(document.page(index)));
            const { reason, message } = yield* Effect.flip(empty.page(0));
            assert.deepStrictEqual([held, reason, message.includes('0 pages')], [[true, true, false, false, false, false], { _tag: 'Missing' }, true]);
        }),
    );
});

describe('writing', () => {
    it.effect(
        'appends edits after the original bytes and drops the superseded revision in a full write',
        Effect.fnUntraced(function* () {
            const original = yield* (yield* samplePdf({})).save();
            const document = yield* PdfDocument.open(original);
            const untouched = yield* document.bytes;
            const drawn = '0 0 m\n'.repeat(5000);
            yield* Effect.flatMap(document.page(0), (page) =>
                Effect.andThen(
                    page.rotate(90),
                    page.paint(() => drawn),
                ),
            );
            const updated = yield* document.bytes;
            const revised = yield* PdfDocument.open(updated);
            const versions = (held: PdfDocument) => held.use('revisions', (pdf) => pdf.countVersions());
            const revisions = yield* versions(revised);
            const rewritten = yield* Effect.flatMap(revised.save({ garbage: 'compact' }), (bytes) => PdfDocument.open(bytes));
            assert.isBelow(updated.length - original.length, drawn.length / 10);
            assert.deepStrictEqual([untouched, updated.slice(0, original.length)], [original, original]);
            assert.strictEqual((yield* readWithQpdf(updated))('pages', 0, 'object', '/Rotate'), 90);
            assert.deepStrictEqual([revisions, yield* versions(rewritten)], [2, 1]);
        }),
    );

    it.effect.prop(
        'writes the pages and title a plain record holds after any edits, writes and reopenings',
        { from: Schema.Literals(Struct.keys(SOURCES)), steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 8 }) },
        Effect.fnUntraced(function* ({ from, steps }) {
            const { password, isAppendOnly = false, ...source } = SOURCES[from];
            const open = (bytes: Uint8Array) => PdfDocument.open(bytes, password === undefined ? {} : { password });
            const bytes = yield* source.bytes;
            const document = yield* from === 'created' ? untitled : open(bytes);
            const turn = (held: PdfDocument, page: number) => Effect.scoped(Effect.flatMap(held.page(page), (turned) => turned.rotate(90)));
            const start = { pages: Array.map(WIDTHS, (width) => ({ width, turn: 0 })), title: from === 'created' || from === 'untitled' ? '' : 'Untitled', bytes };
            yield* Effect.reduce(
                [...steps, Step.cases.Write.make({ member: 'bytes' })],
                () => ({ ...start, document, written: start }),
                (held, step) =>
                    Step.match(step, {
                        Insert: ({ width }) => Effect.as(held.document.insert({ width, height: 100 }), { ...held, pages: Array.append(held.pages, { width, turn: 0 }) }),
                        Turn: ({ page }) => {
                            const at = page % held.pages.length;
                            return Effect.as(turn(held.document, at), { ...held, pages: Array.map(held.pages, (each, index) => (index === at ? { ...each, turn: (each.turn + 90) % 360 } : each)) });
                        },
                        Arrange: ({ order }) => {
                            const picked = Array.map(order, (page) => page % held.pages.length);
                            return Effect.as(held.document.arrange(picked), { ...held, pages: Array.map(picked, (page) => Array.getUnsafe(held.pages, page)) });
                        },
                        Name: ({ title }) => Effect.as(Metadata.write(held.document, { info: { Title: title } }), { ...held, title }),
                        Reopen: () => (held.written.bytes.length === 0 ? Effect.succeed(held) : Effect.map(open(held.written.bytes), (reopened) => ({ ...held.written, document: reopened, written: held.written }))),
                        Write: Effect.fnUntraced(function* ({ member }) {
                            const written = yield* member === 'bytes' ? held.document.bytes : held.document.save();
                            const read = yield* readWithQpdf(written, password);
                            const pages = Array.makeBy(held.pages.length + 1, (page) => ({ width: read('pages', page, 'object', '/MediaBox', 2), turn: read('pages', page, 'object', '/Rotate') ?? 0 }));
                            assert.deepStrictEqual({ pages, title: read('trailer', '/Info', '/Title') ?? 'u:' }, { pages: [...held.pages, { width: undefined, turn: 0 }], title: `u:${held.title}` });
                            const isAppended = member === 'bytes' || isAppendOnly;
                            assert.isTrue(!isAppended || Bytes.Equivalence(written.subarray(0, held.bytes.length), held.bytes));
                            return { ...held, bytes: isAppended ? written : held.bytes, written: { pages: held.pages, title: held.title, bytes: written } };
                        }),
                    }),
            );
        }),
        { arbitrary: { runs: 100 } },
    );

    it.effect(
        'linearizes with a dictionary of the length written',
        Effect.fnUntraced(function* () {
            const linearized = yield* (yield* samplePdf({}, {})).save({ linearize: true });
            yield* readWithQpdf(linearized);
            assert.include(new TextDecoder('latin1').decode(linearized.subarray(0, 1024)), `/Linearized 1 /L ${linearized.length} `);
        }),
    );

    it.effect(
        'subsets fonts in the written copy and leaves the open document whole',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* Annotation.stamp(document, [0], { content: Annotation.StampContent.cases.Text.make({ text: 'Subset', font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 72, width: 200, height: 60 }) });
            const programs = yield* embeddedPrograms(document);
            const whole = yield* document.save();
            const subset = yield* document.save({ subsetFonts: true });
            assert.isNotEmpty(programs);
            assert.isBelow(subset.length, whole.length / 2);
            assert.deepStrictEqual(yield* Effect.flatMap(PdfDocument.open(subset), pageTexts), ['Subset']);
            assert.deepStrictEqual(yield* embeddedPrograms(document), programs);
        }),
    );

    it.effect.each([
        { password: 'user', matched: ['userpasswordmatched', 'ownerpasswordmatched'] },
        { password: 'owner', matched: ['ownerpasswordmatched', 'userpasswordmatched'] },
    ] as const)(
        'protects a file whose $password password opens it without the permission withheld',
        Effect.fnUntraced(function* ({ password, matched: [held, other] }) {
            const read = yield* readWithQpdf(yield* locked(WITHHELD, 'Page'), password);
            assert.deepStrictEqual([read('encrypt', held), read('encrypt', other), read('encrypt', 'capabilities', 'modifyother'), read('encrypt', 'capabilities', 'extract')], [true, false, false, true]);
        }),
    );

    it.effect(
        'removes protection for the owner, or for a user once told to ignore permissions',
        Effect.fnUntraced(function* () {
            const bytes = yield* locked(WITHHELD, 'Confidential');
            const attempts = [{ password: 'owner' }, { password: 'user', ignorePermissions: true }, { password: 'user' }] as const;
            const outcomes = yield* Effect.forEach(attempts, ({ password, ...options }) =>
                Effect.flatMap(PdfDocument.open(bytes, { password }), (document) => document.save({ protection: 'None', ...options })).pipe(
                    Effect.flatMap((plain) => PdfDocument.open(plain)),
                    Effect.flatMap(pageTexts),
                    Effect.match({ onFailure: Struct.get('reason'), onSuccess: ([text]) => text }),
                ),
            );
            assert.deepStrictEqual(outcomes, ['Confidential', 'Confidential', { _tag: 'PasswordRequired' }]);
        }),
    );
});

describe('assembling', () => {
    it.effect(
        'takes the chosen pages of each source in their order, an encrypted one included',
        Effect.fnUntraced(function* () {
            const source = yield* PdfDocument.open(yield* locked(PASSWORDS, 'First', 'Second', 'Third'), { password: 'user' });
            const assembled = yield* PdfDocument.assemble([{ document: source, pages: [2, 0] }, { document: yield* samplePdf({ lines: ['Fourth'] }) }]);
            yield* readWithQpdf(assembled);
            assert.deepStrictEqual(yield* pageTexts(assembled), ['Third', 'First', 'Fourth']);
        }),
    );

    it.effect.each([{ parts: [[0], [1, 2]] }, { parts: [[0, 1], [2]] }, { parts: [[0], [1], [2]] }] as const)(
        'answers every reader alike once cut into $parts and put together',
        Effect.fnUntraced(function* ({ parts }) {
            const document = yield* reviewed('Plan');
            const [first, ...rest] = parts;
            const assembled = yield* PdfDocument.assemble([{ document, pages: first }, ...rest.map((pages) => ({ document, pages }))]);
            assert.deepStrictEqual(yield* review(assembled), yield* review(document));
        }),
    );

    it.effect(
        'puts a number behind a name two sources share, and follows each reference to the page of its own source',
        Effect.fnUntraced(function* () {
            const { pages, fields, outline, tags, files, layers } = yield* review(
                yield* PdfDocument.assemble([
                    { document: yield* reviewed('Plan'), pages: [2, 0] },
                    { document: yield* reviewed('Section'), pages: [0] },
                ]),
            );
            const to = (page: number) => Option.some(Destination.cases.Internal.make({ page, view: Destination.View.cases.Fit.make({}) }));
            assert.deepStrictEqual(pages, [
                { label: 'A-6', text: ['Plan Third', 'Plan sum'], comments: ['Plan comment 2'], links: [to(0)] },
                { label: 'iii', text: ['Plan First', 'Plan total'], comments: ['Plan comment 0'], links: [to(1)] },
                { label: 'iii', text: ['Section First', 'Section total'], comments: ['Section comment 0'], links: [to(2)] },
            ]);
            assert.deepStrictEqual(fields, [
                ['sum', 'Plan sum', 0],
                ['total', 'Plan total', 1],
                ['total 2', 'Section total', 2],
            ]);
            assert.deepStrictEqual(
                outline.map(({ title, destination, children }) => [title, destination === undefined ? undefined : Option.some(destination), children.length]),
                [
                    ['Plan plans', to(1), 0],
                    ['Plan details', to(0), 0],
                    ['Section plans', to(2), 0],
                ],
            );
            assert.deepStrictEqual(
                Option.map(tags, (roots) => roots.map((root) => StructureElement.elementsOf([root]).map(({ name, id, kids }) => [name, Option.getOrNull(id), ...kids.filter((kid) => kid._tag === 'Content').map(({ page }) => page)]))),
                Option.some([
                    [
                        ['Document', null],
                        ['P', 'lead', 1],
                        ['Sect', null],
                        ['P', null, 0],
                    ],
                    [
                        ['Document', null],
                        ['P', 'lead 2', 2],
                    ],
                ]),
            );
            assert.deepStrictEqual(
                [files, layers],
                [
                    [
                        ['data 2.csv', 'Section'],
                        ['data.csv', 'Plan'],
                    ],
                    [
                        ['Plan shown', true],
                        ['Plan hidden', false],
                        ['Section shown', true],
                        ['Section hidden', false],
                    ],
                ],
            );
        }),
    );

    it.effect(
        'leaves nothing of a page left out in the file',
        Effect.fnUntraced(function* () {
            const document = yield* reviewed('Plan');
            yield* document.arrange([2]);
            const readable = new TextDecoder('latin1').decode(yield* document.save({ streams: 'decompressed' }));
            assert.deepStrictEqual(
                ['Plan-drawing-0', 'Plan comment 0', 'Plan total', 'Plan level 1', 'Plan-drawing-2', 'Plan comment 2', 'Plan sum', 'Plan details'].filter((text) => readable.includes(text)),
                ['Plan-drawing-2', 'Plan comment 2', 'Plan sum', 'Plan details'],
            );
        }),
    );

    it.effect(
        'keeps each source layer state when sources disagree on the base state',
        Effect.fnUntraced(function* () {
            const alpha = yield* writeLayers('Alpha', (shown, hidden) => ({ D: { BaseState: 'OFF', ON: [shown] }, Configs: [{ BaseState: 'OFF', ON: [hidden] }] }));
            const beta = yield* writeLayers('Beta', (_shown, hidden) => ({ D: { BaseState: 'ON', OFF: [hidden] } }));
            const bytes = yield* (yield* PdfDocument.assemble([{ document: alpha }, { document: beta }])).save();
            const { groups } = yield* Effect.flatMap(PdfDocument.open(bytes), OptionalContent.read);
            const alternate = ['trailer', '/Root', '/OCProperties', '/Configs', 0] as const;
            const read = yield* readWithQpdf(bytes);
            assert.deepStrictEqual(
                groups.map(({ name, visible }) => [name, visible]),
                [
                    ['Alpha shown', true],
                    ['Alpha hidden', false],
                    ['Beta shown', true],
                    ['Beta hidden', false],
                ],
            );
            assert.deepStrictEqual([read(...alternate, '/BaseState'), ...[0, 1].flatMap((index) => ['/ON', '/OFF'].map((state) => read(...alternate, state, index, '/Name')))], ['/Unchanged', 'u:Alpha hidden', 'u:Alpha shown', undefined, undefined]);
        }),
    );

    it.effect(
        'carries the transparency group of a page',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('group', (pdf) => {
                pdf.findPage(0).put('Group', { Type: 'Group', S: 'Transparency', CS: 'DeviceRGB', I: true });
            });
            const read = yield* readWithQpdf(yield* PdfDocument.assemble([{ document }]));
            assert.deepStrictEqual(read('pages', 0, 'object', '/Group'), { '/Type': '/Group', '/S': '/Transparency', '/CS': '/DeviceRGB', '/I': true });
        }),
    );

    it.effect(
        'repeats a page without the entries one page alone may own, and keeps the entries and names of the catalog',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] });
            yield* document.use('annotation', (pdf) => {
                pdf.findPage(0).put('Annots', [pdf.addObject({ Type: 'Annot', Subtype: 'Text', Rect: [10, 10, 30, 30] })]);
                pdf.findPage(0).put('StructParents', 7);
            });
            yield* Attachment.add(document, { name: 'data.csv', mime: new MIMEType('text/csv'), bytes: Uint8Array.of(1) });
            yield* document.use('catalog', (pdf) => {
                const catalog = pdf.getTrailer().get('Root');
                catalog.put('Lang', pdf.newString('fr'));
                catalog.get('Names').put('Dests', pdf.addObject({ Names: [pdf.newString('start'), [pdf.findPage(0), 'Fit']] }));
            });
            yield* document.arrange([1, 0, 0]);
            const read = yield* readWithQpdf(document);
            assert.deepStrictEqual(yield* pageTexts(document), ['Second', 'First', 'First']);
            assert.deepStrictEqual(
                [0, 1, 2].map((page) => [read('pages', page, 'object', '/Annots', 0, '/Subtype'), read('pages', page, 'object', '/StructParents')]),
                [
                    [undefined, undefined],
                    ['/Text', 7],
                    [undefined, undefined],
                ],
            );
            assert.deepStrictEqual([read('trailer', '/Root', '/Lang'), read('attachments', 'data.csv', 'preferredname')], ['u:fr', 'data.csv']);
        }),
    );

    it.effect(
        'refuses a page a source lacks and changes nothing',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['Only'] });
            const refusals = yield* Effect.all([Effect.flip(PdfDocument.assemble([{ document, pages: [1] }])), Effect.flip(document.arrange([0, 1])), Effect.flip(document.setPageLabels([{ startPage: 1, style: 'Decimal' }]))]);
            assert.deepStrictEqual(refusals.map(Struct.get('reason')), [{ _tag: 'Missing' }, { _tag: 'Missing' }, { _tag: 'Missing' }]);
            assert.deepStrictEqual(yield* pageTexts(document), ['Only']);
        }),
    );
});

describe('page labels', () => {
    it.effect(
        'writes ranges and refuses two that start on one page',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({}, {}, {});
            yield* document.setPageLabels([
                { startPage: 0, style: 'RomanLower', prefix: 'p-', startValue: 1 },
                { startPage: 2, style: 'Decimal', startValue: 10 },
            ]);
            const { reason } = yield* Effect.flip(document.setPageLabels([{ startPage: 0 }, { startPage: 0, style: 'RomanUpper' }]));
            assert.deepStrictEqual(reason, { _tag: 'Invalid' });
            assert.deepStrictEqual((yield* readWithQpdf(document))('pagelabels'), [
                { index: 0, label: { '/S': '/r', '/P': 'u:p-', '/St': 1 } },
                { index: 2, label: { '/S': '/D', '/St': 10 } },
            ]);
        }),
    );

    it.effect(
        'reads ranges from a number tree that holds itself',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({}, {});
            yield* document.use('labels', (pdf) => {
                const tree = pdf.addObject({});
                tree.put('Kids', [pdf.addObject({ Nums: [0, { S: 'r' }] }), tree, pdf.addObject({ Nums: [1, { S: 'D', St: 5 }] })]);
                pdf.getTrailer().get('Root').put('PageLabels', tree);
            });
            assert.deepStrictEqual(yield* document.labels, [
                { startPage: 0, style: 'RomanLower' },
                { startPage: 1, style: 'Decimal', startValue: 5 },
            ]);
        }),
    );
});

describe('edit history', () => {
    it.effect(
        'undoes and redoes a named edit, and leaves nothing of one that fails',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const turned = Effect.scoped(Effect.flatMap(document.page(0), (page) => page.rotate(90)));
            const angle = Effect.scoped(Effect.map(document.page(0), ({ rotation }) => rotation));
            yield* document.transact('Turn page', turned);
            const states = [yield* angle, yield* document.travel('undo'), yield* angle, yield* document.travel('undo'), yield* document.travel('redo'), yield* angle];
            const failed = yield* Effect.flip(document.transact('Turn twice', Effect.andThen(turned, Effect.fail('stopped'))));
            assert.deepStrictEqual([states, failed, yield* angle, yield* document.history], [[90, true, 0, false, true, 90], 'stopped', 90, { position: 1, steps: ['Turn page'] }]);
        }),
    );

    it.effect(
        'ends at a write, which an open transaction refuses',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const turned = Effect.scoped(Effect.flatMap(document.page(0), (page) => page.rotate(90)));
            const { reason } = yield* Effect.flip(document.transact('Turn and write', Effect.andThen(turned, document.bytes)));
            yield* document.transact('Turn', turned);
            const angle = (yield* readWithQpdf(yield* document.bytes))('pages', 0, 'object', '/Rotate');
            assert.deepStrictEqual([reason, angle, yield* document.history, yield* document.travel('undo')], [{ _tag: 'Invalid' }, 90, { position: 0, steps: [] }, false]);
        }),
    );
});
