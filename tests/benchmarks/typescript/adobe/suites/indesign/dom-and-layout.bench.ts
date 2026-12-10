import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { InDesignFixture } from '@rasm/testing/adobe/indesign-fixture';
import { InDesignLease } from '@rasm/testing/adobe/indesign-lease';
import { Preflight } from '@rasm/testing/adobe/preflight';
import { Effect, FileSystem, Formatter, Option, Ref } from 'effect';
import { aroundAll, describe, expect, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

interface InDesignContext {
    readonly preflight: Effect.Success<ReturnType<typeof Preflight.acquire>>;
    readonly doc10p: Effect.Success<ReturnType<typeof InDesignLease.open>>;
    readonly doc50p: Effect.Success<ReturnType<typeof InDesignLease.open>>;
}

// --- [STATE] ---------------------------------------------------------------------------

const state = Ref.makeUnsafe(Option.none<InDesignContext>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireContext = (): InDesignContext => state.pipe(Ref.getUnsafe, Option.getOrThrow);

const grepReflowBody = (): string =>
    `const { NothingEnum } = require("indesign");
app.findGrepPreferences = NothingEnum.NOTHING;
app.changeGrepPreferences = NothingEnum.NOTHING;
${String.raw`app.findGrepPreferences.findWhat = "\\b(architecture|editorial|typography)\\b";`}
app.changeGrepPreferences.changeTo = "$1";
app.changeGrepPreferences.pointSize = 11;
const hits = doc.findGrep();
doc.changeGrep();
doc.recompose();
app.findGrepPreferences = NothingEnum.NOTHING;
app.changeGrepPreferences = NothingEnum.NOTHING;
return { digest: "grep:" + doc.pages.length + ":" + hits.length, value: hits.length, metrics: { frames_per_op: doc.textFrames.length } };`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('indesign bulk DOM, redraw/undo matrix, preflight, routes, and PDF export', () => {
    aroundAll((runSuite) =>
        Effect.gen(function* () {
            const preflight = yield* Preflight.acquire('indesign');
            const f10 = yield* InDesignFixture.build(preflight.session, 'editorial10p');
            const f50 = yield* InDesignFixture.build(preflight.session, 'editorial50p');
            const doc10p = yield* InDesignLease.open(preflight.session, f10.path);
            const doc50p = yield* InDesignLease.open(preflight.session, f50.path);
            expect(doc10p.initialFrames).toBe(f10.pages * f10.framesPerPage);
            expect(doc50p.initialFrames).toBe(f50.pages * f50.framesPerPage);
            yield* Ref.set(state, Option.some({ preflight, doc10p, doc50p }));
            yield* Effect.promise(runSuite).pipe(Effect.ensuring(Ref.set(state, Option.none())));
            yield* preflight.recorder.flush();
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise),
    );

    it('separates bulk everyItem() DOM updates from indexed proxy loop over 500 textFrames', async ({ bench }) => {
        const { doc50p } = requireContext();
        await bench.compare(
            bench('id 500-frames bulk everyItem (easy)', async () => {
                const { sample } = await Effect.runPromise(
                    doc50p.runRolledBack(
                        `const frames = doc.textFrames.everyItem();
const ids = frames.id;
frames.nonprinting = false;
const sum = ids.reduce((a, b) => (a + b) | 0, 0);
return { digest: "bulk:" + ids.length + ":" + sum, value: ids.length, metrics: { frames_per_op: ids.length } };`,
                    ),
                );
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('id 500-frames indexed proxy loop (hard)', async () => {
                const { sample } = await Effect.runPromise(
                    doc50p.runRolledBack(
                        `const count = doc.textFrames.length;
let sum = 0;
for (let i = 0; i < count; i++) {
  const frame = doc.textFrames.item(i);
  sum = (sum + frame.id) | 0;
  frame.nonprinting = false;
}
return { digest: "indexed:" + count + ":" + sum, value: count, metrics: { frames_per_op: count } };`,
                    ),
                );
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 6, warmupIterations: 1 },
        );
        requireContext().preflight.recorder.digest('id 500-frames bulk everyItem (easy)');
        requireContext().preflight.recorder.digest('id 500-frames indexed proxy loop (hard)');
        requireContext().preflight.recorder.sensitivity({ easy: 'id 500-frames bulk everyItem (easy)', hard: 'id 500-frames indexed proxy loop (hard)', minRatio: 2 });
    });

    it('measures 10p vs 50p GREP reflow across enableRedraw/FAST_ENTIRE_SCRIPT matrix', async ({ bench }) => {
        const { doc10p, doc50p } = requireContext();
        await bench.compare(
            bench('id 10p grep reflow no-redraw fast-undo (easy)', async () => {
                const { sample } = await Effect.runPromise(doc10p.runRolledBack(grepReflowBody(), { redraw: false, fastUndo: true }));
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('id 50p grep reflow redraw entire-script (hard)', async () => {
                const { sample } = await Effect.runPromise(doc50p.runRolledBack(grepReflowBody(), { redraw: true, fastUndo: false }));
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 6, warmupIterations: 1 },
        );
        requireContext().preflight.recorder.digest('id 10p grep reflow no-redraw fast-undo (easy)');
        requireContext().preflight.recorder.digest('id 50p grep reflow redraw entire-script (hard)');
        requireContext().preflight.recorder.sensitivity({ easy: 'id 10p grep reflow no-redraw fast-undo (easy)', hard: 'id 50p grep reflow redraw entire-script (hard)', minRatio: 2.5 });
    });

    it('runs 50-page preflight walk and Perso-Arabic World-Ready composer switch', async ({ bench }) => {
        const { doc50p } = requireContext();
        await bench('id 50p preflight walk + world-ready composer', async () => {
            const { sample } = await Effect.runPromise(
                doc50p.runRolledBack(
                    `const profiles = app.preflightProfiles.everyItem().getElements();
const profile = profiles[0];
const proc = app.preflightProcesses.add(doc, profile);
let rows = 0;
try { proc.waitForProcess(); rows = proc.aggregatedResults[2].length; } finally { proc.remove(); }
const stories = doc.stories.everyItem().getElements();
let overset = 0;
for (let i = 0; i < stories.length; i++) { if (stories[i].overflows) overset++; }
doc.stories.everyItem().paragraphs.everyItem().composer = "Adobe World-Ready Paragraph Composer";
doc.recompose();
return { digest: "preflight:" + rows + ":" + overset + ":" + stories.length, value: rows };`,
                ),
            );
            return requireContext().preflight.recorder.capture(sample);
        }).run({ iterations: 6, warmupIterations: 1 });
        requireContext().preflight.recorder.digest('id 50p preflight walk + world-ready composer');
    });

    it('measures Atelier active-route 100-item inspection', async ({ bench }) => {
        const { preflight, doc50p } = requireContext();
        await bench('id 100-frame inspect', async () => {
            const { sample, value } = await Effect.runPromise(
                preflight.session.executeTimed({
                    body: `const { app } = require("indesign");
const doc = app.documents.itemByID(${doc50p.id});
const frames = doc.textFrames.everyItem().getElements().slice(0, 100);
const bounds = frames.map((f) => f.geometricBounds);
let acc = 0; for (let i = 0; i < bounds.length; i++) { acc += Math.round(bounds[i][0] + bounds[i][2]); }
return { digest: "inspect100:" + frames.length + ":" + acc, value: frames.length };`,
                }),
            );
            expect(Option.getOrThrow(value)).toBe(100);
            return preflight.recorder.capture(sample);
        }).run({ iterations: 8, warmupIterations: 2 });
        preflight.recorder.digest('id 100-frame inspect');
    });

    it('measures 10-page PDF/X-4 export throughput and cleans temporary output', async ({ bench }) => {
        const { preflight, doc10p } = requireContext();
        const exportDir = join(import.meta.dirname, '../../../../../../.artifacts/bench/adobe/exports');
        const exportPdf = join(exportDir, 'indesign-10p.pdf');
        await Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            yield* fs.makeDirectory(exportDir, { recursive: true });
        }).pipe(Effect.provide(layer), Effect.runPromise);
        await bench(
            'id 10p pdf-x4 export',
            {
                beforeEach: () => FileSystem.FileSystem.use((fs) => fs.remove(exportPdf, { force: true })).pipe(Effect.provide(layer), Effect.runPromise),
                afterEach: () => FileSystem.FileSystem.use((fs) => fs.remove(exportPdf, { force: true })).pipe(Effect.provide(layer), Effect.runPromise),
            },
            async () => {
                const { sample, value } = await Effect.runPromise(
                    preflight.session.executeTimed({
                        body: `const { app, ExportFormat, UserInteractionLevels } = require("indesign");
const prior = app.scriptPreferences.userInteractionLevel;
app.scriptPreferences.userInteractionLevel = UserInteractionLevels.NEVER_INTERACT;
try {
  const doc = app.documents.itemByID(${doc10p.id});
  const preset = app.pdfExportPresets.itemByName("[PDF/X-4:2008]");
  if (!preset.isValid) throw new Error("Missing PDF/X-4 export preset");
  doc.exportFile(ExportFormat.PDF_TYPE, ${Formatter.formatJson(exportPdf)}, false, preset);
  return { digest: "pdfx4:" + doc.pages.length, value: doc.pages.length };
} finally {
  app.scriptPreferences.userInteractionLevel = prior;
}`,
                    }),
                );
                const bytes = await FileSystem.FileSystem.use((fs) => fs.readFile(exportPdf)).pipe(Effect.provide(layer), Effect.runPromise);
                expect(bytes.byteLength).toBeGreaterThan(0);
                expect(new TextDecoder().decode(bytes.subarray(0, 5))).toBe('%PDF-');
                expect(Option.getOrThrow(value)).toBe(10);
                return preflight.recorder.capture({ ...sample, digest: `${sample.digest}:${bytes.byteLength}` });
            },
        ).run({ iterations: 6, warmupIterations: 1 });
        requireContext().preflight.recorder.digest('id 10p pdf-x4 export');
    });
});
