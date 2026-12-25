import { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, Exit, Filter, Function, HashSet, Number, Option, Predicate, Record, Schema, type Scope, Stream, Struct, UndefinedOr } from 'effect';
import type { DocumentPermission, Document as Opened, PageBox, PDFDocument, PDFObject, PDFPage } from 'mupdf';
import { Mupdf } from '#/engines/mupdf';
import { PdfObject } from '#/engines/pdf-object';
import { Qpdf } from '#/engines/qpdf';
import { PdfError } from '#/errors';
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
    media: Schema.optionalKey(Schema.String),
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

const Label = Schema.Struct({ start: Schema.Natural, style: Schema.optionalKey(Schema.Literals(Struct.keys(STYLES))), prefix: Schema.optionalKey(Schema.String), first: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey) });

const Labels = Schema.Array(Label).check(Schema.makeFilter((ranges) => new Set(ranges.map(Struct.get('start'))).size === ranges.length || 'page label ranges starting on distinct pages'));

class Document {
    static readonly OpenOptions = OpenOptions;
    static readonly SaveOptions = SaveOptions;
    static readonly Permission = Permission;
    static readonly Label = Label;

    // --- [ACQUISITION]

    static readonly open: (source: Uint8Array | RandomAccess, options?: typeof OpenOptions.Type) => Effect.Effect<Document, PdfError, Scope.Scope> = Effect.fn('Document.open')(function* (source: Uint8Array | RandomAccess, options: typeof OpenOptions.Type = {}) {
        const { password, media, ...conversion } = yield* decodeOpenOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'open options')));
        const engine = yield* Mupdf.load;
        const from = Predicate.isUint8Array(source) ? source : yield* engine.acquire('document source', ({ Stream: Reader }) => new Reader({ fileSize: () => source.size, read: source.read, close: Function.constVoid }));
        const opened: Opened = yield* engine.acquire(
            media ?? 'document',
            (library) => library.Document.openDocument(from, media),
            (cause) => (isRefusal(cause) ? { _tag: 'Unsupported', engine: 'mupdf' } : MALFORMED),
        );
        const access = password === undefined ? 0 : opened.authenticatePassword(password);
        yield* access === 0 && opened.needsPassword() ? PdfError.of({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' }, 'document') : Effect.void;
        const pdf = opened.asPDF();
        yield* pdf === null && media === undefined ? PdfError.of(MALFORMED, 'document') : Effect.void;
        yield* pdf !== null && (conversion.layout !== undefined || conversion.style !== undefined) ? PdfError.of({ _tag: 'Invalid' }, 'layout and style of a PDF') : Effect.void;
        return yield* pdf === null || conversion.page !== undefined ? Document.#draw(engine, opened, conversion) : Document.#held(new Document(engine, pdf, source, access >= USER_ACCESS ? password : undefined));
    });

    static readonly create: Effect.Effect<Document, PdfError, Scope.Scope> = Effect.flatMap(Mupdf.load, (engine) =>
        Effect.flatMap(
            engine.acquire('document', ({ PDFDocument: Created }) => new Created()),
            (pdf) => Document.#held(new Document(engine, pdf)),
        ),
    );

    static readonly assemble = Effect.fn('Document.assemble')(function* (parts: Array.NonEmptyReadonlyArray<{ readonly document: Document; readonly pages?: Array.NonEmptyReadonlyArray<number> }>) {
        yield* Effect.forEach(parts, ({ document, pages = [] }) => document.#present(pages), { discard: true });
        const output = yield* Document.create;
        yield* output.use('page assembly', (target, _, own) => {
            const sources = parts.map(({ document, pages = document.indices }) => {
                const graft = own(target.newGraftMap());
                pages.forEach((index) => {
                    graft.graftPage(-1, document.#pdf, index);
                    Option.toArray(PdfObject.present(document.#pdf.findPage(index).get('Group'))).forEach((group) => {
                        target.findPage(target.countPages() - 1).put('Group', graft.graftObject(group));
                    });
                });
                return { graft, properties: document.#pdf.getTrailer().get('Root', 'OCProperties') };
            });
            const layered = sources.flatMap(({ graft, properties }) =>
                properties.isDictionary() ? [{ carry: (objects: readonly PDFObject[]) => objects.map((object) => graft.graftObject(object)), groups: PdfObject.elements(properties.get('OCGs')), defaults: properties.get('D'), alternates: PdfObject.elements(properties.get('Configs')) }] : [],
            );
            Array.take(layered, 1).forEach((first) => {
                target
                    .getTrailer()
                    .get('Root')
                    .put('OCProperties', {
                        OCGs: layered.flatMap(({ carry, groups }) => carry(groups)),
                        D: {
                            ...Record.fromEntries(
                                (['Name', 'Creator', 'Intent', 'ListMode'] as const)
                                    .filter((key) => layered.every(({ defaults }) => !defaults.get(key).isNull() && defaults.get(key).toString() === first.defaults.get(key).toString()))
                                    .flatMap((key) => first.carry([first.defaults.get(key)]).map((agreed) => [key, agreed] as const)),
                            ),
                            ...Record.filter(
                                { ...Record.fromIterableWith(['Order', 'RBGroups', 'Locked', 'AS'], (key) => [key, layered.flatMap(({ carry, defaults }) => carry(PdfObject.elements(defaults.get(key))))]), OFF: layered.flatMap(({ carry, groups, defaults }) => carry(groups.filter(visibility(defaults).off))) },
                                Array.isReadonlyArrayNonEmpty,
                            ),
                        },
                        ...Record.filter(
                            {
                                Configs: layered.flatMap(({ carry, groups, alternates }) =>
                                    alternates.flatMap((dictionary) => {
                                        const { base, off } = visibility(dictionary);
                                        const [hidden, shown] = Array.partition(groups, Filter.fromPredicate(off));
                                        return carry([dictionary]).map((copied) => {
                                            Option.toArray(base).forEach(() => {
                                                PdfObject.put(copied, { BaseState: 'Unchanged' satisfies keyof typeof BASE_STATES, ON: carry(shown), OFF: carry(hidden) });
                                            });
                                            return copied;
                                        });
                                    }),
                                ),
                            },
                            Array.isReadonlyArrayNonEmpty,
                        ),
                    });
            });
        });
        return output;
    });

    static readonly #held = (document: Document): Effect.Effect<Document, never, Scope.Scope> => Effect.acquireRelease(Effect.succeed(document), () => Effect.sync(() => document.#release()));

    static readonly #draw: (engine: Mupdf, source: Opened, conversion: Pick<typeof OpenOptions.Type, 'layout' | 'style' | 'page'>) => Effect.Effect<Document, PdfError, Scope.Scope> = Effect.fnUntraced(function* (
        engine: Mupdf,
        source: Opened,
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
        return yield* Document.open(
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

    embed(source: Document, indices: readonly number[], box: PageBox = 'CropBox'): Effect.Effect<readonly { readonly form: number; readonly bounds: Box; readonly transform: Transform }[], PdfError> {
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

    arrange(order: Array.NonEmptyReadonlyArray<number>): Effect.Effect<void, PdfError> {
        return this.#present(order).pipe(
            Effect.andThen(
                this.use('page arrangement', (pdf) => {
                    const catalog = pdf.getTrailer().get('Root').resolve();
                    const names = catalog.get('Names');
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
                }),
            ),
        );
    }

    get labels(): Effect.Effect<readonly (typeof Label.Type)[], PdfError> {
        return this.use('page labels', (pdf) =>
            PdfObject.numberTree(pdf.getTrailer().get('Root', 'PageLabels')).map(([start, range]) =>
                Label.make({
                    start,
                    ...Option.match(
                        Record.findFirst(STYLES, (code) => code === range.get('S').asName()),
                        { onNone: () => ({}), onSome: ([style]) => ({ style }) },
                    ),
                    ...Option.match(PdfObject.text(range.get('P')), { onNone: () => ({}), onSome: (prefix) => ({ prefix }) }),
                    ...(range.get('St').isNumber() && { first: range.get('St').asNumber() }),
                }),
            ),
        );
    }

    setLabels(ranges: readonly (typeof Label.Type)[]): Effect.Effect<void, PdfError> {
        return decodeLabels(ranges).pipe(
            Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'page labels')),
            Effect.tap((labels) => this.#present(labels.map(Struct.get('start')))),
            Effect.flatMap((labels) =>
                this.use('page labels', (pdf, { PDFDocument: statics }) => {
                    pdf.getTrailer().get('Root').delete('PageLabels');
                    labels.forEach(({ start, style, prefix, first }) => pdf.setPageLabels(start, style === undefined ? statics.PAGE_LABEL_NONE : STYLES[style], prefix, first));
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
                      return Predicate.isUint8Array(source) ? source : contents(source);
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

    readonly #rewrite: (options: typeof SaveOptions.Type) => Effect.Effect<Uint8Array, PdfError> = Effect.fn('Document.save')(
        { self: this },
        function* (this: Document, options: typeof SaveOptions.Type) {
            const { subsetFonts = false, linearize = false, protection, ignorePermissions = false, streams, garbage = 'collect', appearance, ...flags } = yield* decodeSaveOptions(options).pipe(Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'save options')));
            const withheld = yield* this.use('document protection', (pdf) => protection !== undefined && !ignorePermissions && !pdf.hasPermission('edit'));
            yield* withheld ? PdfError.of({ _tag: 'PasswordRequired' }, 'owner password') : Effect.void;
            const copy = yield* Document.open(yield* this.bytes, this.password === undefined ? {} : { password: this.password });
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
const decodeLabels = Schema.decodeEffect(Labels);
const decodeBaseState = Schema.decodeUnknownOption(Schema.Literals(Struct.keys(BASE_STATES)));
const isRefusal = Schema.is(Schema.Struct({ message: Schema.String.check(Schema.isStartingWith('cannot find document handler')) }));

const contents = ({ size, read }: RandomAccess): Uint8Array => {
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

const visibility = (dictionary: PDFObject) => {
    const listed = (key: 'ON' | 'OFF'): ReadonlySet<number> => new Set(PdfObject.elements(dictionary.get(key)).map((group) => group.asIndirect()));
    const shown = listed('ON');
    const hidden = listed('OFF');
    const base = Option.match(decodeBaseState(dictionary.get('BaseState').asName()), { onNone: () => BASE_STATES.ON, onSome: (state) => BASE_STATES[state] });
    return { base, off: (group: PDFObject): boolean => hidden.has(group.asIndirect()) || (!shown.has(group.asIndirect()) && Option.getOrElse(base, Function.constFalse)) };
};

const restore = (target: PDFObject, held: PDFObject): void => PdfObject.put(target, Record.fromEntries(PdfObject.entries(held).filter(([key]) => target.get(key).isNull())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Document };
