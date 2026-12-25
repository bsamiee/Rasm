import { Effect, Predicate, type Record, type Scope } from 'effect';
import type mupdf from 'mupdf';
import type { Device, DisplayList, Buffer as Output, PDFPage, Rect } from 'mupdf';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FAILED = { _tag: 'Failed', engine: 'mupdf' } as const satisfies PdfError['reason'];

// --- [TYPES] ---------------------------------------------------------------------------

interface Handle {
    destroy(): void;
}

type Own = <H extends Handle>(handle: H) => H;

class Mupdf {
    static readonly compose = (format: string, pages: readonly { readonly bounds: Rect; readonly draw: (device: Device) => void }[], options: Record.ReadonlyRecord<string, string | boolean>, { Buffer, DocumentWriter }: Mupdf['library'], own: Own): Output => {
        const buffer = own(new Buffer());
        const writer = new DocumentWriter(buffer, format, options);
        own({
            destroy: () => {
                writer.close();
                writer.destroy();
            },
        });
        pages.forEach(({ bounds, draw }) => {
            draw(own(writer.beginPage(bounds)));
            writer.endPage();
        });
        writer.close();
        return buffer;
    };
    static readonly write = (format: string, contents: readonly (PDFPage | DisplayList)[], options: Record.ReadonlyRecord<string, string | boolean>, library: Mupdf['library'], own: Own): string =>
        Mupdf.compose(
            format,
            contents.map((content) => ({ bounds: content.getBounds(), draw: (device) => content.run(device, library.Matrix.identity) })),
            options,
            library,
            own,
        ).asString();
    static readonly load = Effect.tryPromise({ try: () => import('mupdf'), catch: PdfError.from({ _tag: 'Unavailable' }, 'mupdf') }).pipe(Effect.map(({ default: library }) => new Mupdf(library)));

    readonly library;
    constructor(library: typeof mupdf) {
        this.library = library;
    }

    attempt<A>(subject: string, run: (library: Mupdf['library'], own: Own) => A, reason: PdfError['reason'] | ((cause: unknown) => PdfError['reason']) = FAILED): Effect.Effect<A, PdfError> {
        return Effect.suspend(() => {
            const handles = new Set<Handle>();
            const printed = new Set<string>();
            return Effect.try({
                try: () => {
                    this.library.setLog((message) => {
                        printed.add(message);
                    });
                    return run(this.library, (handle) => {
                        handles.add(handle);
                        return handle;
                    });
                },
                catch: (cause) => PdfError.of(Predicate.isFunction(reason) ? reason(cause) : reason, subject, printed.size > 0 ? new Error([...printed].join('\n'), { cause }) : cause),
            }).pipe(
                Effect.ensuring(
                    Effect.sync(() => {
                        [...handles].toReversed().forEach((handle) => handle.destroy());
                        this.library.setLog(null);
                    }),
                ),
                Effect.tap(() => Effect.forEach(printed, (message) => Effect.annotateLogs(Effect.logWarning(message), { engine: FAILED.engine, subject }), { discard: true })),
            );
        });
    }

    acquire<H extends Handle>(subject: string, create: (library: Mupdf['library']) => H, reason?: Parameters<Mupdf['attempt']>[2]): Effect.Effect<H, PdfError, Scope.Scope> {
        return Effect.acquireRelease(this.attempt(subject, create, reason), (handle) => Effect.sync(() => handle.destroy()));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mupdf };
