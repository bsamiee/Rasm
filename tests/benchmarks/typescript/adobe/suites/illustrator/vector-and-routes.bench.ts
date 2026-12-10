import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { IllustratorActionFixture } from '@rasm/testing/adobe/illustrator-action-fixture';
import { IllustratorFixture } from '@rasm/testing/adobe/illustrator-fixture';
import { IllustratorLease } from '@rasm/testing/adobe/illustrator-lease';
import { Preflight } from '@rasm/testing/adobe/preflight';
import { Effect, FileSystem, Formatter, Option, Ref } from 'effect';
import { aroundAll, describe, expect, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

interface IllustratorContext {
    readonly preflight: Effect.Success<ReturnType<typeof Preflight.acquire>>;
    readonly cad500Path: string;
    readonly cad4000Path: string;
    readonly actionSet: { readonly path: string; readonly setName: string; readonly actionName: string };
}

// --- [STATE] ---------------------------------------------------------------------------

const state = Ref.makeUnsafe(Option.none<IllustratorContext>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireContext = (): IllustratorContext => state.pipe(Ref.getUnsafe, Option.getOrThrow);

const selectionBody = (select: string) =>
    `var doc = app.activeDocument;
doc.selection = null;
try {
${select}
  var count = doc.selection.length;
  if (count !== doc.pathItems.length) throw new Error("Selection did not cover fixture paths");
  return { digest: "selection:" + count, value: count, metrics: { paths_per_op: count } };
} finally { doc.selection = null; }`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('illustrator active-route inspection, vector batching, alert suppression, and SVG/PDF export', () => {
    aroundAll((runSuite) =>
        Effect.gen(function* () {
            const preflight = yield* Preflight.acquire('illustrator');
            const small = yield* IllustratorFixture.build(preflight.session, 'cad500');
            const large = yield* IllustratorFixture.build(preflight.session, 'cad4000');
            const actionSet = yield* IllustratorActionFixture.build();
            yield* Ref.set(state, Option.some({ preflight, cad500Path: small.path, cad4000Path: large.path, actionSet }));
            yield* Effect.promise(runSuite).pipe(Effect.ensuring(Ref.set(state, Option.none())));
            yield* preflight.recorder.flush();
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise),
    );

    it('measures the active Atelier route on a 2000-path bounds inspection', async ({ bench }) => {
        const { preflight, cad4000Path } = requireContext();
        await Effect.gen(function* () {
            const lease = yield* IllustratorLease.open(preflight.session, cad4000Path);
            expect(lease.initialPaths).toBe(4000);
            const services = yield* Effect.context<never>();
            yield* Effect.promise(async () => {
                await bench('ai 2000-path bounds', async () => {
                    const { sample, value } = await Effect.runPromiseWith(services)(
                        preflight.session.executeTimed({
                            body: `var doc = app.activeDocument;
var n = Math.min(2000, doc.pathItems.length);
var sum = 0;
for (var i = 0; i < n; i++) { var b = doc.pathItems[i].geometricBounds; sum += Math.round(b[0] + b[1] + b[2] + b[3]); }
return { digest: "bounds:" + n + ":" + sum, value: n, metrics: { paths_per_op: n } };`,
                        }),
                    );
                    expect(Option.getOrThrow(value)).toBe(2000);
                    return preflight.recorder.capture(sample);
                }).run({ iterations: 6, warmupIterations: 1 });
                preflight.recorder.digest('ai 2000-path bounds');
            });
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    it('compares batched Action and menu select/deselect over the same 4000 paths', async ({ bench }) => {
        const { preflight, cad4000Path, actionSet } = requireContext();
        await Effect.gen(function* () {
            const lease = yield* IllustratorLease.open(preflight.session, cad4000Path);
            expect(lease.initialPaths).toBe(4000);
            yield* Effect.acquireRelease(preflight.session.execute(`app.loadAction(new File(${Formatter.formatJson(actionSet.path)})); return true;`), () => preflight.session.execute(`app.unloadAction(${Formatter.formatJson(actionSet.setName)}, ""); return true;`).pipe(Effect.orDie));
            const services = yield* Effect.context<never>();
            yield* Effect.promise(async () => {
                await bench.compare(
                    bench('ai batched action select/deselect', async () => {
                        const { sample } = await Effect.runPromiseWith(services)(
                            preflight.session.executeTimed({
                                body: selectionBody(`app.doScript(${Formatter.formatJson(actionSet.actionName)}, ${Formatter.formatJson(actionSet.setName)}, false);`),
                            }),
                        );
                        return preflight.recorder.capture(sample);
                    }),
                    bench('ai menu select/deselect', async () => {
                        const { sample } = await Effect.runPromiseWith(services)(preflight.session.executeTimed({ body: selectionBody('app.executeMenuCommand("selectall");') }));
                        return preflight.recorder.capture(sample);
                    }),
                    { iterations: 6, warmupIterations: 1 },
                );
                const digest = preflight.recorder.digest('ai batched action select/deselect', 'selection:4000');
                preflight.recorder.digest('ai menu select/deselect', digest);
            });
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    it('separates 500-path vs 4000-path matrix transform', async ({ bench }) => {
        const { preflight, cad500Path, cad4000Path } = requireContext();
        await Effect.forEach(
            [
                { path: cad500Path, count: 500, name: 'ai matrix transform 500 paths (easy)' },
                { path: cad4000Path, count: 4000, name: 'ai matrix transform 4000 paths (hard)' },
            ],
            ({ path, count, name }) =>
                Effect.gen(function* () {
                    const lease = yield* IllustratorLease.open(preflight.session, path);
                    expect(lease.initialPaths).toBe(count);
                    const services = yield* Effect.context<never>();
                    yield* Effect.promise(async () => {
                        await bench(
                            name,
                            {
                                afterEach: () => Effect.runPromiseWith(services)(lease.undo()).then(() => undefined),
                            },
                            async () => {
                                const { sample, value } = await Effect.runPromiseWith(services)(
                                    preflight.session.executeTimed({
                                        body: `app.userInteractionLevel = UserInteractionLevel.DONTDISPLAYALERTS;
var doc = app.activeDocument;
var m = app.getRotationMatrix(15);
var n = Math.min(${count}, doc.pathItems.length);
var sum = 0;
for (var i = 0; i < n; i++) {
  var item = doc.pathItems[i];
  item.transform(m, true, false, false, false, 1, Transformation.CENTER);
  var b = item.geometricBounds;
  sum += Math.round(b[0] + b[2]);
}
return { digest: "xform:" + n + ":" + sum, value: n, metrics: { paths_per_op: n } };`,
                                    }),
                                );
                                expect(Option.getOrThrow(value)).toBe(count);
                                return preflight.recorder.capture(sample);
                            },
                        ).run({ iterations: 6, warmupIterations: 1 });
                        preflight.recorder.digest(name);
                    });
                }).pipe(Effect.scoped),
            { discard: true },
        ).pipe(Effect.runPromise);
        preflight.recorder.sensitivity({ easy: 'ai matrix transform 500 paths (easy)', hard: 'ai matrix transform 4000 paths (hard)', minRatio: 4 });
    });

    it('benchmarks 12-layer visibility batch under DONTDISPLAYALERTS and 4000-path SVG export', async ({ bench }) => {
        const { preflight, cad4000Path } = requireContext();
        const exportDir = join(import.meta.dirname, '../../../../../../.artifacts/bench/adobe/exports');
        const exportSvg = join(exportDir, 'illustrator-4000.svg');
        await FileSystem.FileSystem.use((fs) => fs.makeDirectory(exportDir, { recursive: true })).pipe(Effect.provide(layer), Effect.runPromise);
        await Effect.gen(function* () {
            const lease = yield* IllustratorLease.open(preflight.session, cad4000Path);
            expect(lease.initialPaths).toBe(4000);
            const services = yield* Effect.context<never>();
            yield* Effect.promise(async () => {
                await bench.compare(
                    bench('ai 12-layer visibility toggle batch', async () => {
                        const { sample } = await Effect.runPromiseWith(services)(
                            preflight.session.executeTimed({
                                body: `app.userInteractionLevel = UserInteractionLevel.DONTDISPLAYALERTS;
var doc = app.activeDocument;
var n = doc.layers.length;
for (var i = 0; i < n; i++) { doc.layers[i].visible = (i % 2 === 0); }
for (var j = 0; j < n; j++) { doc.layers[j].visible = true; }
return { digest: "layers:" + n + ":all-visible", value: n };`,
                            }),
                        );
                        return preflight.recorder.capture(sample);
                    }),
                    bench('ai 4000-path svg artboard export', async () => {
                        const { sample } = await Effect.runPromiseWith(services)(
                            preflight.session.executeTimed({
                                body: `app.userInteractionLevel = UserInteractionLevel.DONTDISPLAYALERTS;
var doc = app.activeDocument;
var opts = new ExportOptionsSVG();
opts.embedRasterImages = false;
var f = new File(${Formatter.formatJson(exportSvg)});
doc.exportFile(f, ExportType.SVG, opts);
return { digest: "svg:" + doc.pathItems.length + ":" + f.length, value: f.length };`,
                            }),
                        );
                        return preflight.recorder.capture(sample);
                    }),
                    { iterations: 6, warmupIterations: 1 },
                );
                preflight.recorder.digest('ai 12-layer visibility toggle batch');
                preflight.recorder.digest('ai 4000-path svg artboard export');
            }).pipe(Effect.ensuring(FileSystem.FileSystem.use((fs) => fs.remove(exportSvg, { force: true })).pipe(Effect.provide(layer), Effect.orDie)));
        }).pipe(Effect.scoped, Effect.runPromise);
    });
});
