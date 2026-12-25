import { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, Exit, Filter, Function, HashSet, Number, Option, Order, Predicate, Record, Schema, type Scope, Stream, Struct, UndefinedOr } from 'effect';
import type { DocumentPermission, Document, PageBox, PDFDocument, PDFGraftMap, PDFObject, PDFPage } from 'mupdf';
import { Mupdf } from '#/engines/mupdf';
import { PdfObject } from '#/engines/object';
import { Qpdf } from '#/engines/qpdf';
import { PdfError } from '#/errors';
import { StructureElement } from '#/interchange/structure-element';
import { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const MALFORMED = { _tag: 'Malformed' } as const satisfies PdfError['reason'];
const WRITING = { streams: { compressed: { compress: true }, decompressed: { decompress: true } }, garbage: { collect: 'yes', compact: 'compact', deduplicate: 'deduplicate' }, appearance: { missing: 'yes', all: 'all' } } as const;
const APPEND_ONLY = 2;
const USER_ACCESS = 2;
const STYLES = { Decimal: 'D', RomanUpper: 'R', RomanLower: 'r', LetterUpper: 'A', LetterLower: 'a' } as const;
const PERMISSIONS = {
    print: { denied: '--print=none' },
    'print-hq': { denied: '--print=low' },
    copy: { denied: '--extract=n' },
    edit: { denied: '--modify-other=n' },
    annotate: { denied: '--annotate=n' },
    form: { denied: '--form=n' },
    accessibility: { denied: '--accessibility=n' },
    assemble: { denied: '--assemble=n' },
} as const satisfies Record<DocumentPermission, { readonly denied: string }>;
const ALGORITHMS = { 'AES-256': ['--bits=256'], 'AES-128': ['--bits=128', '--use-aes=y'], 'RC4-128': ['--bits=128', '--use-aes=n'] } as const;
const CARRIED = ['AcroForm', 'AF', 'Dests', 'Lang', 'Names', 'OCProperties', 'Outlines'] as const;
const INHERITED = ['DA', 'Q'] as const;
const LAST_EXTENSION = /(?=\.[^.]*$)|$/v;
const BASE_STATES = { ON: Option.some(false), OFF: Option.some(true), Unchanged: Option.none<boolean>() } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface RandomAccess {
    readonly size: number;
    readonly read: (memory: Uint8Array, offset: number, length: number, position: number) => number;
}

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Extent = Schema.Struct({ width: Positive, height: Positive });

const OpenOptions = Schema.Struct({
    password: Schema.optionalKey(Schema.String),
    mime: Schema.optionalKey(Schema.String),
    layout: Schema.optionalKey(Schema.Struct({ ...Extent.fields, em: Positive })),
    style: Schema.optionalKey(Schema.Struct({ publisher: Schema.Boolean, css: Schema.optionalKey(Schema.String) })),
    page: Schema.optionalKey(Schema.Struct({ ...Extent.fields, alignment: Schema.optionalKey(Transform.Alignment) })),
});

const Permission = Schema.Literals(Struct.keys(PERMISSIONS));

const Protection = Schema.Struct({ ownerPassword: Schema.NonEmptyString, userPassword: Schema.optionalKey(Schema.String), algorithm: Schema.optionalKey(Schema.Literals(Struct.keys(ALGORITHMS))), permissions: Permission.pipe(Schema.ReadonlySet, Schema.optionalKey), encryptMetadata: Schema.optionalKey(Schema.Boolean) });

const SaveOptions = Schema.Struct({
    streams: Schema.optionalKey(Schema.Literals(Struct.keys(WRITING.streams))),
    compressFonts: Schema.optionalKey(Schema.Boolean),
    compressImages: Schema.optionalKey(Schema.Boolean),
    clean: Schema.optionalKey(Schema.Boolean),
    sanitize: Schema.optionalKey(Schema.Boolean),
    objectStreams: Schema.optionalKey(Schema.Boolean),
    ascii: Schema.optionalKey(Schema.Boolean),
    pretty: Schema.optionalKey(Schema.Boolean),
    labels: Schema.optionalKey(Schema.Boolean),
    appearance: Schema.optionalKey(Schema.Literals(Struct.keys(WRITING.appearance))),
    garbage: Schema.optionalKey(Schema.Literals(Struct.keys(WRITING.garbage))),
    regenerateId: Schema.optionalKey(Schema.Boolean),
    subsetFonts: Schema.optionalKey(Schema.Boolean),
    linearize: Schema.optionalKey(Schema.Boolean),
    protection: Schema.optionalKey(Schema.Union([Schema.Literal('None'), Protection])),
    ignorePermissions: Schema.optionalKey(Schema.Boolean),
});

const Label = Schema.Struct({ startPage: Schema.Natural, style: Schema.optionalKey(Schema.Literals(Struct.keys(STYLES))), prefix: Schema.optionalKey(Schema.String), startValue: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey) });

const Labels = Schema.Array(Label).check(Schema.makeFilter((ranges) => new Set(ranges.map(Struct.get('startPage'))).size === ranges.length || 'page label ranges starting on distinct pages'));

class PdfDocument {
    static readonly OpenOptions = OpenOptions;
    static readonly SaveOptions = SaveOptions;
    static readonly Permission = Permission;
    static readonly Label = Label;

    // --- [ACQUISITION]

    static readonly open: (source: Uint8Array | RandomAccess, options?: typeof OpenOptions.Type) => Effect.Effect<PdfDocument, PdfError, Scope.Scope> = Effect.fn('PdfDocument.open')(function* (source: Uint8Array | RandomAccess, options: typeof OpenOptions.Type = {}) {
        const { password, mime, ...conversion } = yield* decodeOpenOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'open options')));
        const engine = yield* Mupdf.load;
        const from = Predicate.isUint8Array(source) ? source : yield* engine.acquire('document source', ({ Stream: Reader }) => new Reader({ fileSize: () => source.size, read: source.read, close: Function.constVoid }));
        const loaded: Document = yield* engine.acquire(
            mime ?? 'document',
            (library) => library.Document.openDocument(from, mime),
            (cause) => (isRefusal(cause) ? { _tag: 'Unsupported', engine: 'mupdf' } : MALFORMED),
        );
        const access = password === undefined ? 0 : loaded.authenticatePassword(password);
        yield* access === 0 && loaded.needsPassword() ? PdfError.of({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' }, 'document') : Effect.void;
        const pdf = loaded.asPDF();
        yield* pdf === null && mime === undefined ? PdfError.of(MALFORMED, 'document') : Effect.void;
        yield* pdf !== null && (conversion.layout !== undefined || conversion.style !== undefined) ? PdfError.of({ _tag: 'Invalid' }, 'layout and style of a PDF') : Effect.void;
        return yield* pdf === null || conversion.page !== undefined ? PdfDocument.#draw(engine, loaded, conversion) : PdfDocument.#held(new PdfDocument(engine, pdf, source, access >= USER_ACCESS ? password : undefined));
    });

    static readonly create: Effect.Effect<PdfDocument, PdfError, Scope.Scope> = Effect.flatMap(Mupdf.load, (engine) =>
        Effect.flatMap(
            engine.acquire('document', ({ PDFDocument: Created }) => new Created()),
            (pdf) => PdfDocument.#held(new PdfDocument(engine, pdf)),
        ),
    );

    static readonly assemble = Effect.fn('PdfDocument.assemble')(function* (parts: Array.NonEmptyReadonlyArray<{ readonly document: PdfDocument; readonly pages?: Array.NonEmptyReadonlyArray<number> }>) {
        yield* Effect.forEach(parts, ({ document, pages = [] }) => document.#present(pages), { discard: true });
        const output = yield* PdfDocument.create;
        const labels = yield* Effect.forEach(parts, ({ document, pages = document.indices }) => Effect.map(document.labels, (ranges) => pages.map((page) => ({ document, page, label: labelOf(ranges, page) }))));
        const placed = labels.flat().map((entry, at) => ({ ...entry, at }));
        const sources = yield* Effect.forEach(
            Map.groupBy(placed, ({ document }) => document),
            Effect.fnUntraced(function* ([document, taken]) {
                const copy = yield* PdfDocument.open(yield* document.decrypted);
                yield* Effect.forEach(Option.toArray(Option.liftPredicate(taken.map(Struct.get('page')), Array.isArrayNonEmpty)), (order) => copy.arrange(order));
                const tags = yield* copy.#tags;
                return yield* output.use('page assembly', (target, _, own) => {
                    const graft = own(target.newGraftMap());
                    const at = taken.map(Struct.get('at'));
                    return { ...graftSource(graft, copy.#pdf), at, tags: StructureElement.relocate(tags, { page: (index) => Option.fromUndefinedOr(at[index]), object: (number) => graft.graftObject(copy.#pdf.newIndirect(number)).asIndirect() }) };
                });
            }, Effect.scoped),
        );
        yield* output.use('page assembly', (target) => joinSources(target, sources));
        yield* Effect.forEach(Option.toArray(Option.liftPredicate(joinTags(sources.map(Struct.get('tags'))), Array.isReadonlyArrayNonEmpty)), (roots) => StructureElement.write(output, roots));
        yield* Effect.when(output.setPageLabels(rangesOf(placed.map(({ label, page }) => Option.getOrElse(label, () => ({ style: 'Decimal' as const, startValue: page + 1 }))))), Effect.succeed(placed.some(({ label }) => Option.isSome(label))));
        return output;
    });

    static readonly #held = (document: PdfDocument): Effect.Effect<PdfDocument, never, Scope.Scope> => Effect.acquireRelease(Effect.succeed(document), () => Effect.sync(() => document.#release()));

    static readonly #draw: (engine: Mupdf, source: Document, conversion: Pick<typeof OpenOptions.Type, 'layout' | 'style' | 'page'>) => Effect.Effect<PdfDocument, PdfError, Scope.Scope> = Effect.fnUntraced(function* (
        engine: Mupdf,
        source: Document,
        { layout, style, page }: Pick<typeof OpenOptions.Type, 'layout' | 'style' | 'page'>,
    ) {
        const output = yield* engine.acquire('converted document', (library) => new library.Buffer());
        const writer = yield* engine.acquire('converted document', (library) => new library.DocumentWriter(output, 'pdf', ''));
        yield* Effect.addFinalizer(() => Effect.sync(() => writer.close()));
        const count = yield* engine.attempt(
            'source layout',
            () => {
                UndefinedOr.map(style, ({ publisher, css = '' }) => source.style(publisher, css));
                UndefinedOr.map(layout, ({ width, height, em }) => source.layout(width, height, em));
                return source.countPages();
            },
            MALFORMED,
        );
        yield* Effect.forEach(
            Array.allocate(count).keys(),
            (index) => {
                const subject = `source page ${index + 1}`;
                return Effect.flatten(
                    engine.attempt(
                        subject,
                        (_, own) => {
                            const loaded = own(source.loadPage(index));
                            const bounds = Box.fromTuple(loaded.getBounds());
                            const { width, height } = page ?? bounds;
                            return Effect.fromOption(
                                Option.map(Transform.viewport(bounds, { width, height }, page?.alignment), (placed) => {
                                    loaded.run(own(writer.beginPage([0, 0, width, height])), placed.toTuple());
                                    writer.endPage();
                                }),
                                () => PdfError.of(MALFORMED, subject),
                            );
                        },
                        MALFORMED,
                    ),
                );
            },
            { discard: true },
        );
        return yield* PdfDocument.open(
            yield* engine.attempt('converted document', () => {
                writer.close();
                return output.asUint8Array().slice();
            }),
        );
    });

    readonly #engine: Mupdf;
    #pdf: PDFDocument;
    readonly #loaded = new Map<{ readonly index: number; readonly object: number }, PDFPage>();
    #transactions = 0;
    #source: Uint8Array | RandomAccess | undefined;
    readonly password: string | undefined;

    private constructor(engine: Mupdf, pdf: PDFDocument, source?: Uint8Array | RandomAccess, password?: string) {
        this.#engine = engine;
        this.#pdf = pdf;
        this.#source = source;
        this.password = password;
    }

    use<A>(subject: string, run: (pdf: PDFDocument, library: Mupdf['library'], own: Parameters<Parameters<Mupdf['attempt']>[1]>[1]) => A, reason?: PdfError['reason']): Effect.Effect<A, PdfError> {
        return this.#engine.attempt(subject, (library, own) => run(this.#pdf, library, own), reason);
    }

    adopt(bytes: Uint8Array): Effect.Effect<void, PdfError> {
        return Effect.suspend(() =>
            this.#transactions > 0
                ? PdfError.of({ _tag: 'Invalid' }, 'write inside a transaction')
                : this.use('document', () => {
                      this.#source = this.#reopen(bytes);
                  }),
        );
    }

    #release(): void {
        this.#loaded.forEach((page) => page.destroy());
        this.#loaded.clear();
        this.#pdf.destroy();
    }

    #reopen(bytes: Uint8Array): Uint8Array {
        const reopened = new this.#engine.library.PDFDocument(bytes);
        UndefinedOr.map(this.password, (password) => reopened.authenticatePassword(password));
        this.#release();
        this.#pdf = reopened;
        return bytes;
    }

    // --- [PAGES]

    get indices(): readonly number[] {
        return Array.allocate(this.#pdf.countPages()).keys().toArray();
    }

    #present(indices: readonly number[]): Effect.Effect<void, PdfError> {
        const count = this.#pdf.countPages();
        return Option.match(
            Array.findFirst(indices, (index) => !Number.Number.isInteger(index) || !Number.between(index, { minimum: 0, maximum: count - 1 })),
            { onNone: () => Effect.void, onSome: (index) => Effect.fail(PdfError.of({ _tag: 'Missing' }, `page index ${index} of ${count} pages`)) },
        );
    }

    page(index: number, { recorded = false }: { readonly recorded?: boolean } = {}): Effect.Effect<Page, PdfError, Scope.Scope> {
        const subject = `page ${index + 1}`;
        return Effect.gen({ self: this }, function* () {
            yield* this.#present([index]);
            const place = { index, object: this.#pdf.findPage(index).asIndirect() };
            const locate = () => {
                const count = this.#pdf.countPages();
                return Iterator.concat([index], Array.allocate(count).keys()).find((at) => at < count && this.#pdf.findPage(at).asIndirect() === place.object) ?? -1;
            };
            const load = () => this.#loaded.getOrInsertComputed(place, () => this.#pdf.loadPage(locate()));
            yield* Effect.acquireRelease(this.#engine.attempt(subject, load), () =>
                Effect.sync(() => {
                    this.#loaded.get(place)?.destroy();
                    this.#loaded.delete(place);
                }),
            );
            return new Page(this, locate, load, recorded ? yield* this.#engine.acquire(subject, () => load().toDisplayList()) : undefined);
        });
    }

    pages<A, E, R>(visit: (page: Page) => Effect.Effect<A, E, R>, indices?: readonly number[]): Stream.Stream<A, E | PdfError, Exclude<R, Scope.Scope>> {
        return this.#present(indices ?? []).pipe(
            Effect.as(Stream.fromIterable(indices ?? this.indices)),
            Stream.unwrap,
            Stream.mapEffect((index) => this.page(index).pipe(Effect.flatMap(visit), Effect.scoped)),
        );
    }

    insert({ width, height }: typeof Extent.Type, at = -1): Effect.Effect<void, PdfError> {
        return this.use('page insertion', (pdf) => pdf.insertPage(at, pdf.addPage([0, 0, width, height], 0, {}, '')));
    }

    embed(source: PdfDocument, indices: readonly number[], box: PageBox = 'CropBox'): Effect.Effect<readonly { readonly form: number; readonly bounds: Box; readonly transform: Transform }[], PdfError> {
        return source.#present(indices).pipe(
            Effect.andThen(
                this.use('page embedding', (pdf, { Buffer, Matrix, Rect }, own) => {
                    const graft = own(pdf.newGraftMap());
                    return indices.map((index) => {
                        const page = own(source.#pdf.loadPage(index));
                        const owner = page.getObject();
                        const content = own(new Buffer());
                        PdfObject.items(owner.get('Contents')).forEach((stream) => {
                            content.writeBuffer(own(stream.readStream()));
                            content.writeLine('');
                        });
                        const bounds = page.getBounds(box);
                        const form = pdf.addStream(content, {
                            Type: 'XObject',
                            Subtype: 'Form',
                            BBox: Rect.transform(bounds, Matrix.invert(page.getTransform())),
                            Resources: Option.match(PdfObject.present(owner.getInheritable('Resources')), { onNone: () => ({}), onSome: (resources) => graft.graftObject(resources) }),
                            Group: Option.match(PdfObject.present(owner.get('Group')), { onNone: () => ({ S: 'Transparency' }), onSome: (group) => graft.graftObject(group) }),
                        });
                        return { form: form.asIndirect(), bounds: Box.fromTuple(bounds), transform: Transform.fromTuple(page.getTransform()) };
                    });
                }),
            ),
        );
    }

    get #tags(): Effect.Effect<readonly StructureElement[], PdfError> {
        return StructureElement.read(this).pipe(
            Effect.map(Option.getOrElse((): readonly StructureElement[] => [])),
            Effect.catchReason('PdfError', 'Malformed', (_, error) => Effect.as(Effect.logWarning(error), [])),
        );
    }

    arrange(order: Array.NonEmptyReadonlyArray<number>): Effect.Effect<void, PdfError> {
        return Effect.gen({ self: this }, function* () {
            yield* this.#present(order);
            const left = Array.difference(this.indices, order);
            const ranges = yield* this.labels;
            const tags = left.length === 0 ? [] : yield* this.#tags;
            yield* this.use('page arrangement', (pdf) => {
                const catalog = pdf.getTrailer().get('Root').resolve();
                const names = catalog.get('Names');
                const removed = left.map((index) => pdf.findPage(index));
                const gone = new Set(removed.flatMap((page) => PdfObject.items(page.get('Annots')).map((annotation) => annotation.asIndirect())));
                pdf.rearrangePages([...order]);
                const rebuilt = pdf.getTrailer().get('Root');
                restore(rebuilt, catalog);
                restore(rebuilt.get('Names'), names);
                this.indices.reduce<HashSet.HashSet<number>>((seen, index) => {
                    const page = pdf.findPage(index);
                    const id = page.asIndirect();
                    [page]
                        .filter(() => HashSet.has(seen, id))
                        .forEach(() => {
                            pdf.deletePage(index);
                            pdf.insertPage(index, pdf.addObject(Record.fromEntries(PdfObject.entries(page).filter(([key]) => !['Annots', 'B', 'StructParents'].includes(key)))));
                        });
                    return HashSet.add(seen, id);
                }, HashSet.empty());
                removed.slice(0, 1).forEach(() => {
                    ['Fields', 'CO']
                        .map((key) => ({ key, fields: rebuilt.get('AcroForm', key) }))
                        .filter(({ fields }) => fields.isArray())
                        .forEach(({ key, fields }) => {
                            rebuilt.get('AcroForm').put(
                                key,
                                PdfObject.elements(fields).flatMap((field) => keepFields(field, gone)),
                            );
                        });
                    ['StructTreeRoot', 'MarkInfo'].forEach((key) => {
                        rebuilt.delete(key);
                    });
                });
                removed.forEach((object) => {
                    clearEntries(object);
                });
            });
            const kept = StructureElement.relocate(tags, { page: (index) => Option.liftPredicate(order.indexOf(index), (at) => at >= 0), object: Function.identity });
            yield* Effect.forEach(Option.toArray(Option.liftPredicate(kept, Array.isReadonlyArrayNonEmpty)), (roots) => StructureElement.write(this, roots));
            yield* ranges.length === 0 ? Effect.void : this.setPageLabels(rangesOf(order.map((page) => Option.getOrElse(labelOf(ranges, page), () => ({ style: 'Decimal' as const, startValue: page + 1 })))));
        });
    }

    get labels(): Effect.Effect<readonly (typeof Label.Type)[], PdfError> {
        return this.use('page labels', (pdf) =>
            PdfObject.numberTree(pdf.getTrailer().get('Root', 'PageLabels')).map(([startPage, range]) =>
                Label.make({
                    startPage,
                    ...Option.match(
                        Record.findFirst(STYLES, (code) => code === range.get('S').asName()),
                        { onNone: () => ({}), onSome: ([style]) => ({ style }) },
                    ),
                    ...Option.match(PdfObject.text(range.get('P')), { onNone: () => ({}), onSome: (prefix) => ({ prefix }) }),
                    ...(range.get('St').isNumber() && { startValue: range.get('St').asNumber() }),
                }),
            ),
        );
    }

    setPageLabels(ranges: readonly (typeof Label.Type)[]): Effect.Effect<void, PdfError> {
        return decodeLabels(ranges).pipe(
            Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'page labels')),
            Effect.tap((labels) => this.#present(labels.map(Struct.get('startPage')))),
            Effect.flatMap((labels) =>
                this.use('page labels', (pdf, { PDFDocument: statics }) => {
                    pdf.getTrailer().get('Root').delete('PageLabels');
                    labels.forEach(({ startPage, style, prefix, startValue }) => pdf.setPageLabels(startPage, style === undefined ? statics.PAGE_LABEL_NONE : STYLES[style], prefix, startValue));
                }),
            ),
        );
    }

    // --- [HISTORY]

    transact<A, E, R>(name: string, edits: Effect.Effect<A, E, R>): Effect.Effect<A, E | PdfError, R> {
        return Effect.acquireUseRelease(
            this.use(name, (pdf) => {
                pdf.enableJournal();
                pdf.beginOperation(name);
                this.#transactions += 1;
            }),
            () => edits,
            (_, exit) =>
                this.use(name, (pdf) => {
                    this.#transactions -= 1;
                    Exit.match(exit, {
                        onSuccess: () => {
                            pdf.endOperation();
                        },
                        onFailure: () => {
                            pdf.abandonOperation();
                        },
                    });
                }),
        );
    }

    get history(): Effect.Effect<{ readonly position: number; readonly steps: readonly string[] }, PdfError> {
        return this.use('edit history', (pdf) => pdf.getJournal());
    }

    travel(direction: 'undo' | 'redo'): Effect.Effect<boolean, PdfError> {
        return this.use(direction, (pdf) => {
            const possible = direction === 'undo' ? pdf.canUndo() : pdf.canRedo();
            [direction].filter(() => possible).forEach((step) => pdf[step]());
            return possible;
        });
    }

    // --- [OUTPUT]

    get bytes(): Effect.Effect<Uint8Array, PdfError> {
        return Effect.suspend(() => {
            const held = this.#source;
            const isWritten = held !== undefined && !this.#pdf.hasUnsavedChanges();
            return this.#transactions > 0 && !isWritten
                ? PdfError.of({ _tag: 'Invalid' }, 'write inside a transaction')
                : this.use('document', (pdf, _, own) => {
                      const source = isWritten
                          ? held
                          : this.#reopen(
                                own(pdf.saveToBuffer(pdf.canBeSavedIncrementally() ? { incremental: held !== undefined, compress: true } : { garbage: WRITING.garbage.collect }))
                                    .asUint8Array()
                                    .slice(),
                            );
                      this.#source = source;
                      return Predicate.isUint8Array(source) ? source : readContents(source);
                  });
        });
    }

    get decrypted(): Effect.Effect<Uint8Array, PdfError> {
        return Effect.flatMap(
            this.use('document encryption', (pdf) => pdf.getTrailer().get('Encrypt').isNull()),
            (plain) => (plain ? this.bytes : this.save({ protection: 'None', ignorePermissions: true })),
        );
    }

    save(options?: typeof SaveOptions.Type): Effect.Effect<Uint8Array, PdfError> {
        return this.use('signature flags', (pdf) => (pdf.getTrailer().get('Root', 'AcroForm', 'SigFlags').asNumber() & APPEND_ONLY) !== 0).pipe(Effect.flatMap((isAppendOnly) => (options === undefined && isAppendOnly ? this.bytes : this.#rewrite(options ?? {}))));
    }

    readonly #rewrite: (options: typeof SaveOptions.Type) => Effect.Effect<Uint8Array, PdfError> = Effect.fn('PdfDocument.save')(
        { self: this },
        function* (this: PdfDocument, options: typeof SaveOptions.Type) {
            const { subsetFonts = false, linearize = false, protection, ignorePermissions = false, streams, garbage = 'collect', appearance, ...flags } = yield* decodeSaveOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'save options')));
            const withheld = yield* this.use('document protection', (pdf) => protection !== undefined && !ignorePermissions && !pdf.hasPermission('edit'));
            yield* withheld ? PdfError.of({ _tag: 'PasswordRequired' }, 'owner password') : Effect.void;
            const copy = yield* PdfDocument.open(yield* this.bytes, this.password === undefined ? {} : { password: this.password });
            const written = yield* copy.use('document write', (pdf, _, own) => {
                [pdf].filter(() => subsetFonts).forEach((embedded) => embedded.subsetFonts());
                const settings = {
                    ...Struct.renameKeys(flags, { compressFonts: 'compress-fonts', compressImages: 'compress-images', objectStreams: 'objstms', regenerateId: 'regenerate-id' }),
                    ...UndefinedOr.map(streams, (mode) => WRITING.streams[mode]),
                    garbage: WRITING.garbage[garbage],
                    ...UndefinedOr.map(appearance, (mode) => ({ appearance: WRITING.appearance[mode] })),
                    ...(protection !== undefined && { encrypt: 'none' }),
                };
                return own(pdf.saveToBuffer(settings)).asUint8Array().slice();
            });
            const rewriting = [...(linearize ? ['--linearize'] : []), ...(protection === undefined || protection === 'None' ? [] : encryption(protection))];
            return Array.isReadonlyArrayNonEmpty(rewriting) ? yield* Qpdf.rewrite(written, [...(this.password === undefined ? [] : [`--password=${this.password}`]), ...rewriting]) : written;
        },
        Effect.scoped,
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOpenOptions = Schema.decodeEffect(Schema.toType(OpenOptions));
const decodeSaveOptions = Schema.decodeEffect(Schema.toType(SaveOptions));
const isTexts = Schema.is(Schema.Array(Schema.String));
const decodeLabels = Schema.decodeEffect(Labels);
const decodeBaseState = Schema.decodeUnknownOption(Schema.Literals(Struct.keys(BASE_STATES)));
const isRefusal = Schema.is(Schema.Struct({ message: Schema.String.check(Schema.isStartingWith('cannot find document handler')) }));

const readContents = ({ size, read }: RandomAccess): Uint8Array => {
    const memory = new Uint8Array(size);
    Array.unfold(0, (at) => {
        const count = at < size ? read(memory, at, size - at, at) : 0;
        return count > 0 ? Option.some([at, at + count]) : Option.none();
    });
    return memory;
};

const encryption = ({ ownerPassword, userPassword = '', algorithm = 'AES-256', permissions = new Set(Permission.literals), encryptMetadata = true }: typeof Protection.Type): readonly string[] => [
    '--allow-weak-crypto',
    '--encrypt',
    `--user-password=${userPassword}`,
    `--owner-password=${ownerPassword}`,
    ...ALGORITHMS[algorithm],
    ...Permission.literals.toReversed().flatMap((permission) => (permissions.has(permission) ? [] : [PERMISSIONS[permission].denied])),
    ...(encryptMetadata ? [] : ['--cleartext-metadata']),
    '--',
];

// --- [PAGE_LABELS]

const labelOf = (ranges: readonly (typeof Label.Type)[], page: number): Option.Option<Omit<typeof Label.Type, 'startPage' | 'startValue'> & { readonly startValue: number }> =>
    Option.map(
        Array.findLast(ranges, ({ startPage }) => startPage <= page),
        ({ startPage, startValue = 1, ...range }) => ({ ...range, startValue: startValue + page - startPage }),
    );

const rangesOf = (labels: readonly (Omit<typeof Label.Type, 'startPage' | 'startValue'> & { readonly startValue: number })[]): readonly (typeof Label.Type)[] =>
    labels.flatMap((label, startPage) => {
        const before = labels[startPage - 1];
        return before !== undefined && before.startValue + 1 === label.startValue && before.style === label.style && before.prefix === label.prefix ? [] : [{ ...label, startPage }];
    });

// --- [ASSEMBLY]

const keepFields = (field: PDFObject, gone: ReadonlySet<number>, seen: HashSet.HashSet<number> = HashSet.empty()): readonly PDFObject[] => {
    const id = field.asIndirect();
    const kids = PdfObject.items(field.get('Kids'));
    const kept = gone.has(id) || HashSet.has(seen, id) ? [] : kids.flatMap((kid) => keepFields(kid, gone, HashSet.add(seen, id)));
    PdfObject.put(field, kept.length > 0 && kept.length < kids.length ? { Kids: kept } : {});
    return gone.has(id) || (kids.length > 0 && kept.length === 0) ? [] : [field];
};

const siblings = (first: PDFObject): readonly PDFObject[] => Array.unfold({ item: first, seen: HashSet.empty<number>() }, ({ item, seen }) => (item.isDictionary() && !HashSet.has(seen, item.asIndirect()) ? Option.some([item, { item: item.get('Next'), seen: HashSet.add(seen, item.asIndirect()) }]) : Option.none()));

const listBookmarks = (first: PDFObject): readonly PDFObject[] => siblings(first).flatMap((item) => [item, ...listBookmarks(item.get('First'))]);

const clearEntries = (object: PDFObject): readonly (readonly [string, PDFObject])[] => {
    const entries = PdfObject.entries(object);
    entries.forEach(([key]) => {
        object.delete(key);
    });
    return entries;
};

const graftCleared = (graft: PDFGraftMap, objects: readonly PDFObject[], omitted: readonly string[]) =>
    objects.map((object) => {
        const entries = clearEntries(object);
        return { copy: graft.graftObject(object), entries: entries.filter(([key]) => !omitted.includes(key)) };
    });

const graftSource = (graft: PDFGraftMap, source: PDFDocument) => {
    const catalog = source.getTrailer().get('Root');
    const pages = graftCleared(
        graft,
        Array.makeBy(source.countPages(), (index) => source.findPage(index)),
        ['Parent', 'B'],
    );
    const items = graftCleared(graft, listBookmarks(catalog.get('Outlines', 'First')), ['SE']);
    [...pages, ...items].forEach(({ copy, entries }) =>
        PdfObject.put(
            copy,
            Record.map(Record.fromEntries(entries), (value) => graft.graftObject(value)),
        ),
    );
    return { pages: pages.map(Struct.get('copy')), items: items.map(Struct.get('copy')), entries: Record.getSomes(Record.fromIterableWith(CARRIED, (key) => [key, Option.map(PdfObject.present(catalog.get(key)), (value) => graft.graftObject(value))])) };
};

const nextName = (used: HashSet.HashSet<string>, name: string, at = 2): string => {
    const candidate = name.replace(LAST_EXTENSION, ` ${at}`);
    return HashSet.has(used, candidate) ? nextName(used, name, at + 1) : candidate;
};

const numberDuplicates = <A>(groups: readonly (readonly (readonly [name: string, value: A])[])[]): readonly (readonly { readonly name: string; readonly from: string; readonly value: A }[])[] =>
    Array.mapAccum(groups, HashSet.empty<string>(), (taken, group) =>
        Array.mapAccum(group, HashSet.union(taken, HashSet.fromIterable(group.map(([name]) => name))), (used, [from, value]) => {
            const name = HashSet.has(taken, from) ? nextName(used, from) : from;
            return [HashSet.add(used, name), { name, from, value }] as const;
        }),
    )[1];

const sharedValue = (values: readonly (PDFObject | undefined)[]): Option.Option<PDFObject> => Option.filter(Option.fromUndefinedOr(values[0]), (first) => !first.isNull() && values.every((value) => value?.toString() === first.toString()));

const joinSources = (target: PDFDocument, sources: readonly (ReturnType<typeof graftSource> & { readonly at: readonly number[] })[]): void => {
    const held = (key: (typeof CARRIED)[number]) => sources.flatMap(({ entries }) => Array.fromNullishOr(entries[key]));
    const leaves = Array.sortWith(
        sources.flatMap(({ pages, at }) => Array.zip(pages, at)),
        ([, at]) => at,
        Order.Number,
    ).map(([page]) => page);
    const tree = target.addObject({ Type: 'Pages', Count: leaves.length, Kids: leaves });
    leaves.forEach((page) => {
        page.put('Parent', tree);
    });
    const files = Array.dedupeWith(held('AF').flatMap(PdfObject.elements), PdfObject.isSame);
    PdfObject.put(target.getTrailer().get('Root'), {
        Pages: tree,
        ...joinForms(target, held('AcroForm')),
        ...joinNames(target, sources),
        ...joinOutlines(target, held('Outlines')),
        ...joinLayers(held('OCProperties')),
        ...Record.getSomes<string, unknown>({ Lang: sharedValue(sources.map(({ entries: { Lang } }) => Lang)), AF: Option.liftPredicate(files, Array.isReadonlyArrayNonEmpty) }),
    });
};

const joinForms = (target: PDFDocument, forms: readonly PDFObject[]): Readonly<Record<string, unknown>> => {
    const roots = forms.map((form) => PdfObject.elements(form.get('Fields')));
    numberDuplicates(roots.map((fields) => fields.flatMap((field) => Option.toArray(PdfObject.text(field.get('T'))).map((name) => [name, field] as const))))
        .flat()
        .filter(({ name, from }) => name !== from)
        .forEach(({ name, value }) => {
            value.put('T', target.newString(name));
        });
    Array.zip(forms, roots).forEach(([form, fields]) =>
        fields.forEach((field) => {
            PdfObject.put(
                field,
                Record.filter(
                    Record.fromIterableWith(INHERITED, (key) => [key, form.get(key)]),
                    (value, key) => !value.isNull() && field.get(key).isNull(),
                ),
            );
            removeSignatures(field);
        }),
    );
    const resources = Array.dedupe(forms.flatMap((form) => PdfObject.entries(form.get('DR')).map(([category]) => category)));
    return forms.length === 0
        ? {}
        : {
              AcroForm: target.addObject({
                  Fields: roots.flat(),
                  CO: forms.flatMap((form) => PdfObject.elements(form.get('CO'))),
                  DR: Record.fromIterableWith(resources, (category) => [category, Record.fromEntries(forms.toReversed().flatMap((form) => PdfObject.entries(form.get('DR', category))))]),
                  NeedAppearances: forms.some((form) => form.get('NeedAppearances').asBoolean()),
              }),
          };
};

const removeSignatures = (field: PDFObject, seen: HashSet.HashSet<number> = HashSet.empty()): void => {
    const id = field.asIndirect();
    [field].filter(() => field.get('FT').asName() === 'Sig').forEach((signed) => signed.delete('V'));
    PdfObject.items(field.get('Kids'))
        .filter((kid) => !HashSet.has(seen, kid.asIndirect()))
        .forEach((kid) => removeSignatures(kid, HashSet.add(seen, id)));
};

const joinNames = (target: PDFDocument, sources: readonly Omit<ReturnType<typeof graftSource>, 'at'>[]): Readonly<Record<string, unknown>> => {
    const listed = (category: string) =>
        numberDuplicates(
            sources.map(({ entries: { Names, Dests } }) => [
                ...(Names === undefined ? [] : PdfObject.nameTree(Names.get(category)).map(([key, value]) => [key.asString(), { key: Option.some(key), value }] as const)),
                ...(category !== 'Dests' || Dests === undefined ? [] : PdfObject.entries(Dests).map(([key, value]) => [key, { key: Option.none<PDFObject>(), value }] as const)),
            ]),
        );
    const destinations = listed('Dests');
    sources.forEach(({ pages, items }, index) => {
        const renamed = new Map(destinations[index]?.map(({ from, name }) => [from, name]));
        const holders = [...items, ...pages.flatMap((page) => PdfObject.items(page.get('Annots')))];
        [...holders.map((holder) => [holder, 'Dest'] as const), ...holders.filter((holder) => holder.get('A', 'S').asName() === 'GoTo').map((holder) => [holder.get('A'), 'D'] as const)].forEach(([holder, key]) => {
            const given = holder.get(key);
            Option.toArray(Option.orElse(PdfObject.text(given), () => PdfObject.name(given)))
                .flatMap((from) => Array.fromNullishOr(renamed.get(from)).filter((name) => given.isName() || name !== from))
                .forEach((name) => {
                    holder.put(key, target.newString(name));
                });
        });
    });
    const categories = Array.dedupe(['Dests', ...sources.flatMap(({ entries: { Names } }) => (Names === undefined ? [] : PdfObject.entries(Names).map(([category]) => category)))]);
    const trees = Record.filter(
        Record.fromIterableWith(categories, (category) => [
            category,
            Array.sortWith(
                listed(category)
                    .flat()
                    .map(({ name, from, value: { key, value } }) => ({ key: Option.getOrElse(name === from ? key : Option.none(), () => target.newString(name)), value })),
                ({ key }) => key.asByteString().toHex(),
                Order.String,
            ),
        ]),
        Array.isReadonlyArrayNonEmpty,
    );
    return Record.isEmptyRecord(trees) ? {} : { Names: Record.map(trees, (entries) => target.addObject({ Names: entries.flatMap(({ key, value }) => [key, value]) })) };
};

const joinOutlines = (target: PDFDocument, held: readonly PDFObject[]): Readonly<Record<string, unknown>> => {
    const chains = held.map((outlines) => siblings(outlines.get('First'))).filter(Array.isReadonlyArrayNonEmpty);
    const items = chains.flat();
    return Array.match(items, {
        onEmpty: () => ({}),
        onNonEmpty: (all) => {
            const outlines = target.addObject({ Type: 'Outlines', First: Array.headNonEmpty(all), Last: Array.lastNonEmpty(all), Count: Number.sumAll(all.map((item) => 1 + Math.max(0, item.get('Count').asNumber()))) });
            all.forEach((item) => {
                item.put('Parent', outlines);
            });
            Array.zip(all, all.slice(1)).forEach(([before, after]) => {
                before.put('Next', after);
                after.put('Prev', before);
            });
            return { Outlines: outlines };
        },
    });
};

const joinLayers = (held: readonly PDFObject[]): Readonly<Record<string, unknown>> => {
    const layered = held.filter((properties) => properties.isDictionary()).map((properties) => ({ groups: PdfObject.elements(properties.get('OCGs')), defaults: properties.get('D'), alternates: PdfObject.elements(properties.get('Configs')) }));
    const alternates = layered.flatMap(({ groups, alternates: configurations }) =>
        configurations.map((dictionary) => {
            const { base, isHidden } = visibility(dictionary);
            const [hidden, shown] = Array.partition(groups, Filter.fromPredicate(isHidden));
            PdfObject.put(dictionary, Option.isSome(base) ? { BaseState: 'Unchanged' satisfies keyof typeof BASE_STATES, ON: shown, OFF: hidden } : {});
            return dictionary;
        }),
    );
    return layered.length === 0
        ? {}
        : {
              OCProperties: {
                  OCGs: layered.flatMap(Struct.get('groups')),
                  D: {
                      ...Record.getSomes(Record.fromIterableWith(['Name', 'Creator', 'Intent', 'ListMode'], (key) => [key, sharedValue(layered.map(({ defaults }) => defaults.get(key)))])),
                      ...Record.filter(
                          { ...Record.fromIterableWith(['Order', 'RBGroups', 'Locked', 'AS'], (key) => [key, layered.flatMap(({ defaults }) => PdfObject.elements(defaults.get(key)))]), OFF: layered.flatMap(({ groups, defaults }) => groups.filter(visibility(defaults).isHidden)) },
                          Array.isReadonlyArrayNonEmpty,
                      ),
                  },
                  ...(alternates.length > 0 && { Configs: alternates }),
              },
          };
};

const joinTags = (forests: readonly (readonly StructureElement[])[]): readonly StructureElement[] => {
    const elements = forests.map(StructureElement.elementsOf);
    const scoped = ({ name, namespace }: Pick<StructureElement, 'name' | 'namespace'>) => `${Option.getOrElse(namespace, () => '')} ${name}`;
    const mapped = new Map(
        elements
            .flat()
            .toReversed()
            .flatMap((element) => Option.toArray(element.role).map((role) => [scoped(element), role] as const)),
    );
    const named = numberDuplicates(elements.map((group) => group.flatMap(({ id }) => Option.toArray(id).map((name) => [name, undefined] as const))));
    return forests.flatMap((forest, index) => {
        const ids = new Map(named[index]?.map(({ from, name }) => [from, name]));
        const renamed = (id: string) => ids.get(id) ?? id;
        return Array.match(forest, {
            onEmpty: () => [],
            onNonEmpty: StructureElement.elements.modify((group) =>
                group.map((element) => {
                    const other = Option.filter(element.role, (role) => mapped.get(scoped(element)) !== role);
                    return {
                        ...element,
                        name: Option.getOrElse(other, () => element.name),
                        namespace: Option.isSome(other) ? Option.none() : element.namespace,
                        id: Option.map(element.id, renamed),
                        attributes: element.attributes.map((attribute) => ({ ...attribute, values: Record.map(attribute.values, (value, key) => (key === 'Headers' && isTexts(value) ? value.map(renamed) : value)) })),
                    };
                }),
            ),
        });
    });
};

const visibility = (dictionary: PDFObject) => {
    const listed = (key: 'ON' | 'OFF'): ReadonlySet<number> => new Set(PdfObject.elements(dictionary.get(key)).map((group) => group.asIndirect()));
    const shown = listed('ON');
    const hidden = listed('OFF');
    const base = Option.match(decodeBaseState(dictionary.get('BaseState').asName()), { onNone: () => BASE_STATES.ON, onSome: (state) => BASE_STATES[state] });
    return { base, isHidden: (group: PDFObject): boolean => hidden.has(group.asIndirect()) || (!shown.has(group.asIndirect()) && Option.getOrElse(base, Function.constFalse)) };
};

const restore = (target: PDFObject, held: PDFObject): void => PdfObject.put(target, Record.fromEntries(PdfObject.entries(held).filter(([key]) => target.get(key).isNull())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfDocument };
