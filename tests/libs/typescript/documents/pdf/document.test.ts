import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, describe, it } from '@effect/vitest';
import { Assembly } from '@rasm/pdf/assembly';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { DocumentFile } from '@rasm/pdf/document-file.node';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Bytes, Effect, FileSystem, Schema } from 'effect';
import type { PDFDocument } from 'mupdf';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const embeddedPrograms = (document: PDFDocument) =>
    Array.makeBy(document.countObjects() - 1, (index) => document.newIndirect(index + 1))
        .filter((object) => object.isDictionary() && object.get('Type').asName() === 'FontDescriptor')
        .flatMap((descriptor) =>
            ['FontFile', 'FontFile2', 'FontFile3']
                .map((key) => descriptor.get(key))
                .filter((object) => object.isStream())
                .map((object) => object.readStream().asUint8Array().slice()),
        );

// --- [TESTS] ---------------------------------------------------------------------------

describe('PDF documents', () => {
    it.prop('maps a box to its corner rectangle and back', { x: Schema.Int, y: Schema.Int, width: Schema.Natural, height: Schema.Natural }, ({ x, y, width, height }) => {
        const box = Box.make({ x, y, width, height });
        const corners = Document.box.set(box);
        assert.deepStrictEqual(corners, [x, y, x + width, y + height]);
        assert.deepStrictEqual(Document.box.get(corners), box);
    });

    it.effect(
        'opens an encrypted file for either password and tells a missing one from a wrong one',
        Effect.fnUntraced(function* () {
            const locked = yield* Encryption.protect(yield* samplePdf({}), { userPassword: 'user', ownerPassword: 'owner' });
            const outcomes = yield* Effect.forEach(['user', 'owner', 'wrong', undefined], (password) => Document.open(locked, password).pipe(Effect.match({ onFailure: ({ reason }) => reason._tag, onSuccess: (document) => document.countPages() })));
            assert.deepStrictEqual(outcomes, [1, 1, 'PasswordRejected', 'PasswordRequired']);
        }),
    );

    it.effect(
        'accepts whole page indices inside the document alone',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}));
            const accepted = yield* Effect.forEach([0, 1, -1, 2, 0.5, Number.NaN], (index) => Effect.isSuccess(Document.ensurePages(document, [index])));
            assert.deepStrictEqual(accepted, [true, true, false, false, false, false]);
        }),
    );

    it.effect(
        'names an empty document when it holds no page to index',
        Effect.fnUntraced(function* () {
            const empty = yield* Document.create();
            yield* Document.ensurePages(empty, []);
            const { message } = yield* Document.ensurePages(empty, [0]).pipe(Effect.flip);
            assert.include(message, 'empty document');
        }),
    );

    it.effect(
        'reads page boxes from the top left corner of the crop box',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ width: 612, height: 792 }));
            const page = document.findPage(0);
            page.put('CropBox', [18, 72, 588, 772]);
            page.put('BleedBox', [24, 82, 574, 762]);
            page.put('TrimBox', [36, 102, 556, 752]);
            page.put('ArtBox', [50, 132, 530, 732]);
            assert.deepStrictEqual(Document.boundaries(yield* Document.page(document, 0)), {
                MediaBox: Box.make({ x: -18, y: -20, width: 612, height: 792 }),
                CropBox: Box.make({ x: 0, y: 0, width: 570, height: 700 }),
                BleedBox: Box.make({ x: 6, y: 10, width: 550, height: 680 }),
                TrimBox: Box.make({ x: 18, y: 20, width: 520, height: 650 }),
                ArtBox: Box.make({ x: 32, y: 40, width: 480, height: 600 }),
            });
        }),
    );

    it.effect(
        'appends an incremental update after the original bytes and drops the superseded revision in a full write',
        Effect.fnUntraced(function* () {
            const original = yield* samplePdf({});
            const document = yield* Document.open(original);
            yield* Assembly.rotate(document, [0], 90);
            const updated = yield* Document.save(document, Document.WriteOptions.cases.Incremental.make({}));
            const revised = yield* Document.open(updated);
            const versions = revised.countVersions();
            const rewritten = yield* Document.open(yield* Document.save(revised, Document.WriteOptions.cases.Full.make({ garbage: 'compact' })));
            assert.deepStrictEqual(updated.slice(0, original.length), original);
            assert.strictEqual((yield* qpdf(updated))('pages', 0, 'object', '/Rotate'), 90);
            assert.deepStrictEqual([versions, rewritten.countVersions()], [2, 1]);
        }),
    );

    it.effect.each([{ order: ['Incremental', 'Incremental', 'Incremental'] }, { order: ['Full', 'Full', 'Full'] }, { order: ['Full', 'Incremental', 'Full'] }, { order: ['Incremental', 'Full', 'Incremental'] }] as const)(
        'holds every edit in each of its writes, $order',
        Effect.fnUntraced(function* ({ order }) {
            const plain = yield* samplePdf({}, {}, {});
            const locked = yield* Encryption.protect(plain, { userPassword: 'user', ownerPassword: 'owner' });
            const created = yield* Document.create();
            [0, 1, 2].forEach(() => {
                created.insertPage(-1, created.addPage([0, 0, 100, 100], 0, {}, ''));
            });
            const sources = [
                { document: yield* Document.open(plain), original: plain },
                { document: yield* Document.open(locked, 'owner'), original: locked, password: 'owner' },
                { document: created, original: new Uint8Array() },
            ];
            yield* Effect.forEach(
                sources,
                Effect.fnUntraced(function* ({ document, original, password }: (typeof sources)[number]) {
                    const pages = yield* Effect.forEach([0, 1, 2], (index) => Document.page(document, index));
                    const written = yield* Effect.forEach(
                        order,
                        Effect.fnUntraced(function* (mode, at) {
                            pages[at]?.getObject().put('Rotate', 90 * (at + 1));
                            const bytes = yield* Document.save(document, Document.WriteOptions.cases[mode].make({}));
                            const read = yield* qpdf(bytes, password);
                            return [mode === 'Full' || Bytes.Equivalence(bytes.subarray(0, original.length), original), ...[0, 1, 2].map((index) => read('pages', index, 'object', '/Rotate') ?? 0)];
                        }),
                    );
                    assert.deepStrictEqual(written, [
                        [true, 90, 0, 0],
                        [true, 90, 180, 0],
                        [true, 90, 180, 270],
                    ]);
                }),
            );
        }),
    );

    it.effect(
        'opens a linearized write with a dictionary of its own length',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}));
            const linearized = yield* Document.save(document, Document.WriteOptions.cases.Full.make({ linearize: true }));
            yield* qpdf(linearized);
            assert.include(new TextDecoder('latin1').decode(linearized.subarray(0, 1024)), `/Linearized 1 /L ${linearized.length} `);
        }),
    );

    it.effect(
        'subsets embedded fonts in the written copy and leaves the open document whole',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            yield* Annotations.stamp(document, [0], { content: Annotations.Content.cases.Text.make({ text: 'Subset', font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 72, width: 200, height: 60 }) });
            const programs = embeddedPrograms(document);
            const whole = yield* Document.save(document);
            const subset = yield* Document.save(document, Document.WriteOptions.cases.Full.make({ subsetFonts: true }));
            const saved = yield* Document.open(subset);
            const layout = yield* Text.extract({ document: saved, index: 0 });
            assert.isNotEmpty(programs);
            assert.isNotEmpty(embeddedPrograms(saved));
            assert.isBelow(subset.length, whole.length / 2);
            assert.strictEqual(layout.text().trim(), 'Subset');
            assert.deepStrictEqual(embeddedPrograms(document), programs);
        }),
    );

    it.effect(
        'reads a file from disk and names a path leading to no file',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const file = yield* fs.makeTempFileScoped();
            yield* fs.writeFile(file, yield* samplePdf({}, {}));
            const outcomes = yield* Effect.forEach([file, `${file}.absent`, `${file}/child`], (path) => DocumentFile.open(path).pipe(Effect.match({ onFailure: ({ reason }) => reason._tag, onSuccess: (document) => document.countPages() })));
            assert.deepStrictEqual(outcomes, [2, 'Missing', 'Missing']);
        }, Effect.provide(layer)),
    );
});
