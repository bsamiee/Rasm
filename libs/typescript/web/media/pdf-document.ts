import { Array, Effect, FiberSet, Match, Option, Record, String, Struct, type Types } from 'effect';
import { Atom } from 'effect/reactivity';
import { getDocument, PasswordException, PDFDataRangeTransport, PDFWorker, ResponseException } from 'pdfjs-dist';
import { MediaError } from '#/error';
import { pdfjsAssets } from '#/pdfjs-assets';

// --- [TYPES] ---------------------------------------------------------------------------

type Source = NonNullable<Parameters<typeof getDocument>[0]>;

// --- [SERVICES] ------------------------------------------------------------------------

const worker = Atom.make(
    Effect.acquireRelease(
        Effect.sync(() => PDFWorker.create({ port: new Worker(new URL('pdfjs-dist/build/pdf.worker.min.mjs', import.meta.url), { type: 'module' }) })),
        (created) =>
            Effect.sync(() => {
                created.port.terminate();
                created.destroy();
            }),
    ),
).pipe(Atom.keepAlive);

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = Effect.fn('open')(function* (source: Source, subject: string) {
    const shared = yield* Atom.getResult(worker);
    const directories = Record.map(pdfjsAssets.directories, (directory) => `${import.meta.env.BASE_URL}${pdfjsAssets.path}/${directory}/`);
    const task = yield* Effect.acquireRelease(
        Effect.sync(() => getDocument({ ...directories, ...source, worker: shared })),
        (loading) => Effect.promise(loading.destroy.bind(loading)),
    );
    return yield* Effect.tryPromise({
        try: () => task.promise,
        catch: Match.type<unknown>().pipe(
            Match.when(Match.instanceOf(PasswordException), MediaError.of('Protected', subject)),
            Match.when((cause: unknown) => cause instanceof ResponseException && cause.missing === true, MediaError.of('Missing', subject)),
            Match.when(Match.instanceOf(ResponseException), MediaError.of('Unavailable', subject)),
            Match.orElse(MediaError.of('Unreadable', subject)),
        ),
    });
});
const pages = Effect.fn('pages')(function* (file: File, { concurrency }: { readonly concurrency: Types.Concurrency }) {
    const unreadable = MediaError.of('Unreadable', file.name);
    const fetches = yield* FiberSet.make<void, MediaError>();
    const fetchRange = yield* FiberSet.runtime(fetches)();
    const range: PDFDataRangeTransport = Object.assign(new PDFDataRangeTransport(file.size, null), {
        requestDataRange: (begin: number, end: number) => fetchRange(Effect.tryPromise({ try: () => file.slice(begin, end).bytes(), catch: unreadable }).pipe(Effect.flatMap((chunk) => Effect.sync(() => range.onDataRange(begin, chunk))))),
    });
    const failed = fetches.pipe(FiberSet.join, Effect.andThen(Effect.interrupt));
    const document = yield* Effect.raceFirst(open({ range, disableAutoFetch: true, disableStream: true }, file.name), failed);
    const [labels, proxies] = yield* Effect.raceFirst(
        Effect.all([Effect.tryPromise({ try: () => document.getPageLabels(), catch: unreadable }), Effect.forEach(Array.range(1, document.numPages), (number) => Effect.tryPromise({ try: () => document.getPage(number), catch: unreadable }), { concurrency })], { concurrency: 'unbounded' }),
        failed,
    );
    return Array.map(proxies, (page, index) => ({
        ...Struct.pick(page.getViewport({ scale: 1 }), ['width', 'height']),
        ...Array.get(labels ?? [], index).pipe(
            Option.filter(String.isNonEmpty),
            Option.map((label) => ({ label })),
            Option.getOrUndefined,
        ),
    }));
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PdfDocument = Object.assign(
    Atom.family((source: Source & { readonly url: string | URL }) => Atom.make(open(source, `${source.url}`))),
    { open, pages },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfDocument };
