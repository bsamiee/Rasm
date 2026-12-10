import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { assert, describe, it } from '@effect/vitest';
import createQpdf from '@neslinesli93/qpdf-wasm';
import { Assembly } from '@rasm/pdf/assembly';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { DocumentFile } from '@rasm/pdf/document-file.node';
import { PdfError } from '@rasm/pdf/errors';
import { Navigation } from '@rasm/pdf/interactive/navigation';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Box } from '@rasm/vector/primitives/box';
import { Cause, Effect, ErrorReporter, Option, Record, Schema } from 'effect';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORRUPT = new Uint8Array([0x25, 0x50, 0x44, 0x46, 0x2d, 0x62, 0x61, 0x64]);
const BOX_COORD = Schema.Int.check(Schema.isBetween({ minimum: -500, maximum: 500 }));
const BOX_SPAN = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 800 }));

// --- [MODELS] --------------------------------------------------------------------------

const QpdfDump = Schema.fromJsonString(Schema.Struct({ qpdf: Schema.Tuple([Schema.Unknown, Schema.Record(Schema.String, Schema.Unknown)]) }));
const LinearizedDict = Schema.Struct({ value: Schema.Struct({ '/Linearized': Schema.Finite, '/L': Schema.Int }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractAllText = (bytes: Uint8Array) =>
    Document.open(bytes).pipe(
        Effect.flatMap((document) =>
            Effect.forEach(Document.indices(document), (index) => Text.extract({ document, index }).pipe(Effect.map((layout) => layout.text().trim()))),
        ),
        Effect.scoped,
    );

const runQpdf = (bytes: Uint8Array, args: readonly string[]) =>
    Effect.promise(async () => {
        const stdout: string[] = [];
        const stderr: string[] = [];
        const qpdf = await createQpdf({
            print: (line) => {
                stdout.push(line);
            },
            printErr: (line) => {
                stderr.push(line);
            },
            quit: (_, thrown) => {
                throw thrown;
            },
            thisProgram: 'qpdf',
        });
        qpdf.FS.writeFile('input.pdf', bytes);
        const code = qpdf.callMain(['input.pdf', ...args]);
        return { code, stdout, stderr, files: qpdf.FS.readdir('/') };
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Document, DocumentFile, and PdfError contracts', () => {
    it.prop(
        'round-trips arbitrary finite boxes through Document.box Iso',
        { x: BOX_COORD, y: BOX_COORD, width: BOX_SPAN, height: BOX_SPAN },
        ({ x, y, width, height }) => {
            const box = Box.make({ x, y, width, height });
            const rect = Document.box.set(box);
            assert.deepStrictEqual(rect, [x, y, x + width, y + height]);
            assert.deepStrictEqual(Document.box.get(rect), box);
        },
        { arbitrary: { seed: 42 } },
    );

    it.effect(
        'rejects malformed bytes and distinguishes missing vs wrong password in Document.open',
        Effect.fnUntraced(function* () {
            const malformed = yield* Document.open(CORRUPT).pipe(Effect.scoped, Effect.flip);
            assert.strictEqual(malformed.reason._tag, 'Malformed');

            const plain = yield* Fixtures.singlePage('Secret payload');
            const locked = yield* Encryption.protect(plain, { userPassword: 'user-pass', ownerPassword: 'owner-pass' });

            const required = yield* Document.open(locked).pipe(Effect.scoped, Effect.flip);
            assert.strictEqual(required.reason._tag, 'PasswordRequired');

            const rejected = yield* Document.open(locked, 'wrong-pass').pipe(Effect.scoped, Effect.flip);
            assert.strictEqual(rejected.reason._tag, 'PasswordRejected');

            const pageCount = yield* Document.open(locked, 'user-pass').pipe(
                Effect.map((doc) => doc.countPages()),
                Effect.scoped,
            );
            assert.strictEqual(pageCount, 1);
        }),
    );

    it.effect.each([
        { label: 'negative index', pages: [-1] },
        { label: 'index equal to page count', pages: [2] },
        { label: 'non-integer index', pages: [0.5] },
        { label: 'NaN index', pages: [Number.NaN] },
    ])(
        'rejects $label in Document.ensurePages with NoSuchElementError',
        Effect.fnUntraced(function* ({ pages }) {
            const bytes = yield* Fixtures.buildPdf([{}, {}]);
            const error = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) => Document.ensurePages(doc, pages)),
                Effect.scoped,
                Effect.flip,
            );
            assert.isTrue(Cause.isNoSuchElementError(error));
        }),
    );

    it.effect(
        'rejects index 0 on an empty document in Document.ensurePages',
        Effect.fnUntraced(function* () {
            const error = yield* Document.create().pipe(
                Effect.flatMap((doc) => Document.ensurePages(doc, [0])),
                Effect.scoped,
                Effect.flip,
            );
            assert.isTrue(Cause.isNoSuchElementError(error));
            assert.include(error.message, 'empty document');
        }),
    );

    it.effect(
        'controls revision count via Document.save Full vs Incremental',
        Effect.fnUntraced(function* () {
            const initial = yield* Fixtures.singlePage('Revision one');
            const incremental = yield* Document.open(initial).pipe(
                Effect.tap((doc) => Assembly.rotate(doc, [0], 90)),
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Incremental.make({}))),
                Effect.scoped,
            );
            const versions = yield* Document.open(incremental).pipe(
                Effect.map((doc) => doc.countVersions()),
                Effect.scoped,
            );
            assert.isAtLeast(versions, 2);

            const rewritten = yield* Document.open(incremental).pipe(
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Full.make({ garbage: 'compact' }))),
                Effect.scoped,
            );
            const compactedVersions = yield* Document.open(rewritten).pipe(
                Effect.map((doc) => doc.countVersions()),
                Effect.scoped,
            );
            assert.strictEqual(compactedVersions, 1);
        }),
    );

    it.effect(
        'streams a real file on disk in DocumentFile.open and maps ENOENT to Missing',
        Effect.fnUntraced(function* () {
            const folder = yield* Effect.acquireRelease(
                Effect.sync(() => mkdtempSync(join(tmpdir(), 'rasm-pdf-file-'))),
                (dir) => Effect.sync(() => rmSync(dir, { recursive: true, force: true })),
            );
            const file = join(folder, 'sample.pdf');
            writeFileSync(file, yield* Fixtures.singlePage('Disk stream'));

            const count = yield* DocumentFile.open(file).pipe(Effect.map((doc) => doc.countPages()));
            assert.strictEqual(count, 1);

            const missing = yield* DocumentFile.open(join(folder, 'absent.pdf')).pipe(Effect.flip);
            assert.strictEqual(missing.reason._tag, 'Missing');
        }),
    );

    it('maps PdfError severities, ignore flags, attributes, and Standard designation formatting', () => {
        const info = PdfError.of({ _tag: 'Nonconforming', engine: 'kura', suggested: '2b' }, 'PDF/A-1b');
        assert.strictEqual(info[ErrorReporter.severity], 'Info');
        assert.isTrue(info[ErrorReporter.ignore]);
        assert.include(info.message, 'PDF/A-2b');
        assert.strictEqual(info[ErrorReporter.attributes]['reason'], 'Nonconforming');

        const warn = PdfError.of({ _tag: 'Malformed' }, 'header');
        assert.strictEqual(warn[ErrorReporter.severity], 'Warn');
        assert.isFalse(warn[ErrorReporter.ignore]);

        const fatal = PdfError.of({ _tag: 'Exit', engine: 'qpdf', code: 2 }, '--check');
        assert.strictEqual(fatal[ErrorReporter.severity], 'Error');
        assert.isFalse(fatal[ErrorReporter.ignore]);
    });

    it.effect(
        'terminates PdfObject.numberTree on cyclic /Kids indirect references via Navigation.labels',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([{}, {}]);
            const ranges = yield* Document.open(bytes).pipe(
                Effect.flatMap((doc) =>
                    Effect.sync(() => {
                        const nodeA = doc.addObject({ Nums: [0, { S: doc.newName('r') }] });
                        const nodeB = doc.addObject({ Nums: [1, { S: doc.newName('D') }], Kids: [nodeA] });
                        nodeA.put('Kids', [nodeB]);
                        doc.getTrailer().get('Root').put('PageLabels', nodeA);
                    }).pipe(Effect.andThen(Navigation.labels(doc))),
                ),
                Effect.scoped,
            );
            assert.deepStrictEqual(
                ranges.map(({ start, style }) => ({ start, style })),
                [
                    { start: 0, style: 'RomanLower' },
                    { start: 1, style: 'Decimal' },
                ],
            );
        }),
    );
});

describe('@neslinesli93/qpdf-wasm patch guard and linearization', () => {
    it.effect(
        'linearizes cleanly through Document.save and captures qpdf stdout and JSON metadata via patched options',
        Effect.fnUntraced(function* () {
            const plain = yield* Fixtures.buildPdf([
                { lines: [{ text: 'First page', x: 72, y: 700 }] },
                { lines: [{ text: 'Second page', x: 72, y: 700 }] },
            ]);
            const linearized = yield* Document.open(plain).pipe(
                Effect.flatMap((doc) => Document.save(doc, Document.WriteOptions.cases.Full.make({ linearize: true }))),
                Effect.scoped,
            );
            const checked = yield* runQpdf(linearized, ['--check']);
            assert.strictEqual(checked.code, 0);
            assert.isAbove(checked.stdout.length, 0);
            assert.isTrue(checked.files.includes('input.pdf'));

            const dumped = yield* runQpdf(linearized, ['--json=2', '--json-key=qpdf']);
            assert.strictEqual(dumped.code, 0);
            const {
                qpdf: [, objects],
            } = yield* Schema.decodeEffect(QpdfDump)(dumped.stdout.join('\n'));
            assert.isTrue(Record.values(objects).some((object) => Option.exists(Schema.decodeUnknownOption(LinearizedDict)(object), ({ value }) => value['/L'] === linearized.length)));
        }),
    );

    it.effect(
        'captures qpdf stderr via printErr and preserves Node process.exitCode via patched quit option on failure',
        Effect.fnUntraced(function* () {
            const priorExitCode = process.exitCode;
            process.exitCode = undefined;
            const result = yield* runQpdf(CORRUPT, ['--check']);
            const observedExitCode = process.exitCode;
            process.exitCode = priorExitCode;

            assert.strictEqual(result.code, 2);
            assert.strictEqual(observedExitCode, undefined);
            assert.isAbove(result.stderr.length, 0);
            assert.isTrue(result.stderr.some((line) => line.startsWith('qpdf:')));
        }),
    );
});

describe('Assembly invariants', () => {
    it.effect(
        'preserves page /Group transparency and reconciles conflicting OCProperties BaseState in Assembly.merge',
        Effect.fnUntraced(function* () {
            const baseA = yield* Fixtures.singlePage('Alpha');
            const baseB = yield* Fixtures.singlePage('Beta');

            const sourceA = yield* Document.open(baseA).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        doc.findPage(0).put('Group', doc.addObject({ Type: 'Group', S: 'Transparency', CS: 'DeviceRGB', I: true }));
                        const onGroup = doc.addObject({ Type: 'OCG', Name: doc.newString('LayerA_On') });
                        const offGroup = doc.addObject({ Type: 'OCG', Name: doc.newString('LayerA_Off') });
                        doc.getTrailer()
                            .get('Root')
                            .put('OCProperties', {
                                OCGs: [onGroup, offGroup],
                                D: { Name: doc.newString('Default'), BaseState: doc.newName('OFF'), ON: [onGroup], Order: [onGroup, offGroup] },
                                Configs: [{ Name: doc.newString('AltA'), BaseState: doc.newName('OFF'), ON: [offGroup] }],
                            });
                    }),
                ),
                Effect.flatMap((doc) => Document.save(doc)),
                Effect.scoped,
            );

            const sourceB = yield* Document.open(baseB).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        const onGroup = doc.addObject({ Type: 'OCG', Name: doc.newString('LayerB_On') });
                        const offGroup = doc.addObject({ Type: 'OCG', Name: doc.newString('LayerB_Off') });
                        doc.getTrailer()
                            .get('Root')
                            .put('OCProperties', {
                                OCGs: [onGroup, offGroup],
                                D: { Name: doc.newString('Default'), BaseState: doc.newName('ON'), OFF: [offGroup], Order: [onGroup, offGroup] },
                            });
                    }),
                ),
                Effect.flatMap((doc) => Document.save(doc)),
                Effect.scoped,
            );

            const merged = yield* Assembly.merge([Assembly.Source.make({ bytes: sourceA }), Assembly.Source.make({ bytes: sourceB })]);
            const texts = yield* extractAllText(merged);
            assert.deepStrictEqual(texts, ['Alpha', 'Beta']);

            const inspected = yield* Document.open(merged).pipe(
                Effect.flatMap((doc) =>
                    OptionalContent.groups(doc).pipe(
                        Effect.map((groups) => ({
                            groups: groups.map(({ name, visible }) => ({ name, visible })),
                            page0GroupS: doc.findPage(0).get('Group', 'S').asName(),
                            altBaseState: doc.getTrailer().get('Root', 'OCProperties', 'Configs', 0, 'BaseState').asName(),
                            altOnCount: doc.getTrailer().get('Root', 'OCProperties', 'Configs', 0, 'ON').length,
                            altOffCount: doc.getTrailer().get('Root', 'OCProperties', 'Configs', 0, 'OFF').length,
                        })),
                    ),
                ),
                Effect.scoped,
            );
            assert.strictEqual(inspected.page0GroupS, 'Transparency');
            assert.deepStrictEqual(inspected.groups, [
                { name: 'LayerA_On', visible: true },
                { name: 'LayerA_Off', visible: false },
                { name: 'LayerB_On', visible: true },
                { name: 'LayerB_Off', visible: false },
            ]);
            assert.strictEqual(inspected.altBaseState, 'Unchanged');
            assert.strictEqual(inspected.altOnCount, 1);
            assert.strictEqual(inspected.altOffCount, 1);
        }),
    );

    it.effect(
        'partitions pages into separate PDFs with exact content in Assembly.split',
        Effect.fnUntraced(function* () {
            const source = yield* Fixtures.buildPdf([
                { lines: [{ text: 'One', x: 72, y: 700 }] },
                { lines: [{ text: 'Two', x: 72, y: 700 }] },
                { lines: [{ text: 'Three', x: 72, y: 700 }] },
            ]);
            const parts = yield* Assembly.split({ bytes: source }, [[2, 0], [1]]);
            const texts = yield* Effect.forEach(parts, extractAllText);
            assert.deepStrictEqual(texts, [['Three', 'One'], ['Two']]);
        }),
    );

    it.effect(
        'clones duplicated page objects and strips Annots and StructParents in Assembly.arrange',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([
                { lines: [{ text: 'First', x: 72, y: 700 }] },
                { lines: [{ text: 'Second', x: 72, y: 700 }] },
            ]);
            const result = yield* Document.open(bytes).pipe(
                Effect.tap((doc) =>
                    Effect.sync(() => {
                        const page0 = doc.findPage(0);
                        page0.put('Annots', [doc.addObject({ Type: 'Annot', Subtype: 'Text', Rect: [10, 10, 30, 30] })]);
                        page0.put('StructParents', 7);
                    }),
                ),
                Effect.tap((doc) => Assembly.arrange(doc, [0, 1, 0])),
                Effect.map((doc) => ({
                    count: doc.countPages(),
                    firstId: doc.findPage(0).asIndirect(),
                    dupId: doc.findPage(2).asIndirect(),
                    firstAnnotsNull: doc.findPage(0).get('Annots').isNull(),
                    firstStructParents: doc.findPage(0).get('StructParents').asNumber(),
                    dupAnnotsNull: doc.findPage(2).get('Annots').isNull(),
                    dupStructParentsNull: doc.findPage(2).get('StructParents').isNull(),
                })),
                Effect.scoped,
            );
            assert.strictEqual(result.count, 3);
            assert.notStrictEqual(result.firstId, result.dupId);
            assert.isFalse(result.firstAnnotsNull);
            assert.strictEqual(result.firstStructParents, 7);
            assert.isTrue(result.dupAnnotsNull);
            assert.isTrue(result.dupStructParentsNull);
        }),
    );

    it.effect.each([
        { turns: [90] as const, expected: 90 },
        { turns: [90, 180] as const, expected: 270 },
        { turns: [90, 270] as const, expected: 0 },
        { turns: [180, 180] as const, expected: 0 },
        { turns: [270, 270] as const, expected: 180 },
    ])(
        'composes turns $turns modularly to $expected degrees in Assembly.rotate',
        Effect.fnUntraced(function* ({ turns, expected }) {
            const bytes = yield* Fixtures.buildPdf([{}]);
            const rotation = yield* Document.open(bytes).pipe(
                Effect.tap((doc) => Effect.forEach(turns, (delta) => Assembly.rotate(doc, [0], delta), { discard: true })),
                Effect.map((doc) => doc.findPage(0).getInheritable('Rotate').asNumber()),
                Effect.scoped,
            );
            assert.strictEqual(rotation, expected);
        }),
    );

    it.effect(
        'updates all 5 ISO 32000-2 page boxes accurately in Assembly.setBoundaries',
        Effect.fnUntraced(function* () {
            const bytes = yield* Fixtures.buildPdf([{ width: 612, height: 792 }]);
            const target = {
                MediaBox: Box.make({ x: 0, y: 0, width: 620, height: 800 }),
                CropBox: Box.make({ x: 5, y: 10, width: 600, height: 780 }),
                BleedBox: Box.make({ x: 10, y: 15, width: 590, height: 770 }),
                TrimBox: Box.make({ x: 18, y: 24, width: 574, height: 752 }),
                ArtBox: Box.make({ x: 36, y: 40, width: 538, height: 720 }),
            } as const;
            const observed = yield* Document.open(bytes).pipe(
                Effect.tap((doc) => Assembly.setBoundaries(doc, [0], target)),
                Effect.flatMap((doc) => Document.page(doc, 0)),
                Effect.map(Document.boundaries),
                Effect.scoped,
            );
            assert.deepStrictEqual(observed, {
                MediaBox: Box.make({ x: -5, y: -10, width: 620, height: 800 }),
                CropBox: Box.make({ x: 0, y: 0, width: 600, height: 780 }),
                BleedBox: Box.make({ x: 5, y: 5, width: 590, height: 770 }),
                TrimBox: Box.make({ x: 13, y: 14, width: 574, height: 752 }),
                ArtBox: Box.make({ x: 31, y: 30, width: 538, height: 720 }),
            });
        }),
    );
});
