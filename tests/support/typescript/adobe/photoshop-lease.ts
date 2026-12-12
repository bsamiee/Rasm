import { pathToFileURL } from 'node:url';
import { trend } from '@rasm/nx/benchmark/trend';
import { Array, Cause, Effect, Formatter, Number } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';
import { ClockSample } from '#/adobe/clock-sample';
import { OpenedDocument } from '#/adobe/opened-document';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_FOOTPRINT_SLOPE_BYTES = 512 * 1024;

// --- [COMPOSITION] ---------------------------------------------------------------------

const PhotoshopLease = {
    open: Effect.fn('PhotoshopLease.open')(
        function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, filePath: string) {
            const fileUrl = pathToFileURL(filePath).href;
            const opened = yield* session
                .execute(
                    `const { app, core } = require("photoshop");
const { localFileSystem } = require("uxp").storage;
return await core.executeAsModal(async () => {
  const entry = await localFileSystem.getEntryWithUrl(${Formatter.formatJson(fileUrl)});
  const doc = await app.open(entry);
  return { id: doc.id, count: doc.layers.length };
}, { commandName: "Bench Open Fixture" });`,
                )
                .pipe(Effect.flatMap(OpenedDocument.decode(`Photoshop failed to open ${filePath}`)));
            return {
                id: opened.id,
                initialLayers: opened.count,
                runRolledBack: (commandName: string, body: string, snapshot?: string) =>
                    session.executeTimed({
                        body: `const { app, core, action, imaging } = require("photoshop");
const doc = app.documents.find((d) => d.id === ${opened.id});
if (!doc) throw new Error("Benchmark fixture is not open");
return await core.executeAsModal(async ({ hostControl }) => {
  const suspension = await hostControl.suspendHistory({ documentID: doc.id, name: ${Formatter.formatJson(commandName)} });
  let inner;
${snapshot === undefined ? '' : `const before = (${snapshot});`}
  try {
    inner = await (async () => {
${body}
    })();
  } finally {
    if (action.validateReference({ _ref: "document", _id: doc.id })) {
      await hostControl.resumeHistory(suspension, false);
    }
  }
${snapshot === undefined ? '' : `if ((${snapshot}) !== before) throw new Error("History rollback did not restore state");`}
  return inner;
}, { commandName: ${Formatter.formatJson(commandName)} });`,
                    }),
                measureDisposalLeak: Effect.fnUntraced(function* ({ cycles, tileSize }: { readonly cycles: number; readonly tileSize: number }) {
                    const samples = yield* Effect.forEach(
                        Array.makeBy(cycles, Number.increment),
                        (step) =>
                            Effect.gen(function* () {
                                const timed = yield* session.executeTimed({
                                    body: `const { app, core, imaging } = require("photoshop");
const doc = app.documents.find((d) => d.id === ${opened.id});
if (!doc) throw new Error("Benchmark fixture is not open");
return await core.executeAsModal(async () => {
  const res = await imaging.getPixels({ documentID: doc.id, sourceBounds: { left: 0, top: 0, right: ${tileSize}, bottom: ${tileSize} } });
  try {
  const buf = await res.imageData.getData();
  const checksum = (buf[0] ?? 0) + (buf[buf.length - 1] ?? 0) + buf.length;
  return { digest: "dispose:${tileSize}:" + checksum, value: ${step} };
  } finally { res.imageData.dispose(); }
}, { commandName: "Bench Dispose Cycle" });`,
                                });
                                const footprint = yield* session.readFootprint();
                                return { timed, footprint };
                            }),
                        { concurrency: 1 },
                    );
                    const footprints = samples.map(({ footprint }) => footprint);
                    const fit = trend(footprints);
                    if (fit.theilSenSlope > MAX_FOOTPRINT_SLOPE_BYTES) {
                        return yield* new Cause.IllegalArgumentError(`Photoshop imageData.dispose() leaked memory: Theil-Sen slope ${Math.round(fit.theilSenSlope)} B/iter exceeds ${MAX_FOOTPRINT_SLOPE_BYTES} B/iter`);
                    }
                    const timed = samples.map((entry) => entry.timed.sample);
                    const digests = Array.dedupe(timed.map(({ digest }) => digest));
                    const digest = yield* Array.head(digests).pipe(Effect.fromOption);
                    if (digests.length !== 1) {
                        return yield* new Cause.IllegalArgumentError('Photoshop disposal cycles returned unequal pixel digests');
                    }
                    return ClockSample.Timed.make({
                        outerMs: Number.sumAll(timed.map(({ outerMs }) => outerMs)),
                        localCompileMs: Number.sumAll(timed.map(({ localCompileMs }) => localCompileMs)),
                        hostMs: Number.sumAll(timed.map(({ hostMs }) => hostMs)),
                        rpcAndServerMs: Number.sumAll(timed.map(({ rpcAndServerMs }) => rpcAndServerMs)),
                        digest: `cycles:${cycles}:${digest}`,
                        extras: { phys_footprint_slope_bytes: fit.theilSenSlope },
                    });
                }),
                close: () =>
                    session.execute(`const { app, core } = require("photoshop");
await core.executeAsModal(async () => {
  const doc = app.documents.find((d) => d.id === ${opened.id});
  if (doc) await doc.closeWithoutSaving();
}, { commandName: "Bench Close Fixture" });
return true;`),
            } as const;
        },
        (acquire) => Effect.acquireRelease(acquire, (lease) => lease.close().pipe(Effect.orDie)),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhotoshopLease };
