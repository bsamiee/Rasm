import { Cause, Effect, Formatter, Schema } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';

// --- [MODELS] --------------------------------------------------------------------------

const OpenedIllustration = Schema.Struct({ path: Schema.NonEmptyString, count: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const IllustratorLease = {
    open: Effect.fn('IllustratorLease.open')(
        function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, filePath: string) {
            const opened = yield* session
                .execute(
                    `var prior = app.userInteractionLevel;
app.userInteractionLevel = UserInteractionLevel.DONTDISPLAYALERTS;
try {
  var doc = app.open(new File(${Formatter.formatJson(filePath)}));
  return { path: doc.fullName.fsName, count: doc.pathItems.length };
} finally { app.userInteractionLevel = prior; }`,
                )
                .pipe(
                    Effect.flatMap((reply) => Effect.fromOption(reply, () => new Cause.IllegalArgumentError(`Illustrator failed to open ${filePath}`))),
                    Effect.flatMap(Schema.decodeUnknownEffect(OpenedIllustration)),
                );
            const fixture = `var benchPath = ${Formatter.formatJson(opened.path)};`;
            return {
                initialPaths: opened.count,
                undo: () =>
                    session.execute(`${fixture}
if (app.activeDocument.fullName.fsName !== benchPath) throw new Error("Benchmark fixture is not active");
app.undo();
return app.activeDocument.pathItems.length;`),
                close: () =>
                    session.execute(
                        `${fixture}
for (var i = app.documents.length - 1; i >= 0; i--) {
  var doc = app.documents[i];
  var path; try { path = doc.fullName.fsName; } catch (e) { continue; }
  if (path === benchPath) { doc.close(SaveOptions.DONOTSAVECHANGES); return true; }
}
return false;`,
                    ),
            } as const;
        },
        (acquire) => Effect.acquireRelease(acquire, (lease) => lease.close().pipe(Effect.orDie)),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorLease };
