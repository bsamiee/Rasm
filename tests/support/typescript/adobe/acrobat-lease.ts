import { Cause, Effect, Formatter, Schema } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';

// --- [MODELS] --------------------------------------------------------------------------

const OpenedForm = Schema.Struct({ path: Schema.NonEmptyString, pages: Schema.Int, fields: Schema.Int });

// --- [COMPOSITION] ---------------------------------------------------------------------

const AcrobatLease = {
    open: Effect.fn('AcrobatLease.open')(
        function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, filePath: string) {
            const opened = yield* session
                .execute(`var doc = app.openDoc({ cPath: ${Formatter.formatJson(filePath)}, bHidden: true });
return { path: doc.path, pages: doc.numPages, fields: doc.numFields };`)
                .pipe(
                    Effect.flatMap((reply) => Effect.fromOption(reply, () => new Cause.IllegalArgumentError(`Acrobat failed to open ${filePath}`))),
                    Effect.flatMap(Schema.decodeUnknownEffect(OpenedForm)),
                );
            const target = `var doc = null;
var docs = app.activeDocs;
for (var i = 0; i < docs.length; i++) if (docs[i].path === ${Formatter.formatJson(opened.path)}) { doc = docs[i]; break; }
if (!doc) throw new Error("Benchmark form is not open");`;
            return {
                pages: opened.pages,
                initialFields: opened.fields,
                executeTimed: ({ body }: { readonly body: string }) => session.executeTimed({ body: `${target}\nreturn (function () {\n${body}\n}).call(doc);` }),
                resetForm: () => session.execute(`${target}\ndoc.resetForm(); return doc.numFields;`),
                close: () => session.execute(`${target}\ndoc.closeDoc(true); return true;`),
            } as const;
        },
        (acquire) => Effect.acquireRelease(acquire, (lease) => lease.close().pipe(Effect.orDie)),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AcrobatLease };
