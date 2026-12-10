import { layer } from '@effect/platform-node/NodeServices';
import { AcrobatFixture } from '@rasm/testing/adobe/acrobat-fixture';
import { AcrobatLease } from '@rasm/testing/adobe/acrobat-lease';
import { Preflight } from '@rasm/testing/adobe/preflight';
import { Effect, Option, Ref } from 'effect';
import { aroundAll, describe, expect, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

interface AcrobatContext {
    readonly preflight: Effect.Success<ReturnType<typeof Preflight.acquire>>;
    readonly doc50p: Effect.Success<ReturnType<typeof AcrobatLease.open>>;
}

// --- [STATE] ---------------------------------------------------------------------------

const state = Ref.makeUnsafe(Option.none<AcrobatContext>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireContext = (): AcrobatContext => state.pipe(Ref.getUnsafe, Option.getOrThrow);

const membraneRoundTripBody = (fieldLimit: number): string =>
    `var limit = Math.min(${fieldLimit}, this.numFields);
var pairs = [];
var h = 2166136261;
for (var i = 0; i < limit; i++) {
  var name = this.getNthFieldName(i);
  var f = this.getField(name);
  var v = String(f ? f.valueAsString : "");
  pairs.push(name + "=" + v);
  h = ((h ^ (name.length * 31 + v.length)) * 16777619) >>> 0;
}
return { digest: "caro:" + limit + ":" + h.toString(16), value: pairs.length, metrics: { fields_per_op: limit } };`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('acrobat CARO membrane overhead, delayed batch form updates, and annotation/bookmark walk', () => {
    aroundAll((runSuite) =>
        Effect.gen(function* () {
            const preflight = yield* Preflight.acquire('acrobat');
            const fixture = yield* AcrobatFixture.build('forms50p');
            const doc50p = yield* AcrobatLease.open(preflight.session, fixture.path);
            expect(doc50p.pages).toBe(fixture.pages);
            expect(doc50p.initialFields).toBe(fixture.fields);
            yield* Ref.set(state, Option.some({ preflight, doc50p }));
            yield* Effect.promise(runSuite).pipe(Effect.ensuring(Ref.set(state, Option.none())));
            yield* preflight.recorder.flush();
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise),
    );

    it('separates CARO membrane wrap/unwrap overhead across 10 vs 500 form fields', async ({ bench }) => {
        const { doc50p } = requireContext();
        await bench.compare(
            bench('acrobat caro membrane 10 fields (easy)', async () => {
                const { sample } = await Effect.runPromise(doc50p.executeTimed({ body: membraneRoundTripBody(10) }));
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('acrobat caro membrane 500 fields (hard)', async () => {
                const { sample } = await Effect.runPromise(doc50p.executeTimed({ body: membraneRoundTripBody(500) }));
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 6, warmupIterations: 1 },
        );
        requireContext().preflight.recorder.digest('acrobat caro membrane 10 fields (easy)');
        requireContext().preflight.recorder.digest('acrobat caro membrane 500 fields (hard)');
        requireContext().preflight.recorder.sensitivity({ easy: 'acrobat caro membrane 10 fields (easy)', hard: 'acrobat caro membrane 500 fields (hard)', minRatio: 5 });
    });

    it('compares delayed hierarchical batch form updates against naive un-delayed getNthFieldName loop', async ({ bench }) => {
        const { doc50p } = requireContext();
        const resetAfter = {
            afterEach: async () => {
                await Effect.runPromise(doc50p.resetForm());
            },
        };
        await bench.compare(
            bench('acrobat 500-field update delayed hierarchical (easy)', resetAfter, async () => {
                const { sample } = await Effect.runPromise(
                    doc50p.executeTimed({
                        body: `this.delay = true;
var updated = 0;
var lenSum = 0;
try {
  for (var p = 1; p <= this.numPages; p++) {
    var prefix = "Page" + (p < 10 ? "0" + p : String(p));
    var root = this.getField(prefix);
    var kids = root ? root.getArray() : [];
    for (var k = 0; k < kids.length; k++) {
      var nextVal = "v_" + kids[k].name;
      kids[k].value = nextVal;
      updated++;
      lenSum += nextVal.length;
    }
  }
} finally {
  this.delay = false;
}
this.syncAnnotScan();
return { digest: "form500:" + updated + ":" + lenSum, value: updated, metrics: { fields_per_op: updated } };`,
                    }),
                );
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('acrobat 500-field update naive un-delayed (hard)', resetAfter, async () => {
                const { sample } = await Effect.runPromise(
                    doc50p.executeTimed({
                        body: `var updated = 0;
var lenSum = 0;
for (var i = 0; i < this.numFields; i++) {
  var f = this.getField(this.getNthFieldName(i));
  if (f && f.type === "text") {
    var nextVal = "v_" + f.name;
    f.value = nextVal;
    updated++;
    lenSum += nextVal.length;
  }
}
return { digest: "form500:" + updated + ":" + lenSum, value: updated, metrics: { fields_per_op: updated } };`,
                    }),
                );
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 6, warmupIterations: 1 },
        );
        const delayedDigest = requireContext().preflight.recorder.digest('acrobat 500-field update delayed hierarchical (easy)');
        requireContext().preflight.recorder.digest('acrobat 500-field update naive un-delayed (hard)', delayedDigest);
        requireContext().preflight.recorder.sensitivity({ easy: 'acrobat 500-field update delayed hierarchical (easy)', hard: 'acrobat 500-field update naive un-delayed (hard)', minRatio: 2 });
    });

    it('walks 250 markup annotations and 50 bookmarks across all 50 pages', async ({ bench }) => {
        const { doc50p } = requireContext();
        await bench('acrobat 50p annotation + bookmark walk', async () => {
            const { sample } = await Effect.runPromise(
                doc50p.executeTimed({
                    body: `this.syncAnnotScan();
var annots = this.getAnnots({ nSortBy: ANSB_Page }) || [];
var rectSum = 0;
for (var i = 0; i < annots.length; i++) {
  var r = annots[i].rect || [0, 0, 0, 0];
  rectSum += Math.round(r[0] + r[1] + r[2] + r[3]);
}
var walk = function (node) {
  var kids = node && node.children ? node.children : [];
  var count = 0;
  for (var j = 0; j < kids.length; j++) { count += 1 + walk(kids[j]); }
  return count;
};
var bookmarks = walk(this.bookmarkRoot);
return { digest: "walk:" + annots.length + ":" + bookmarks + ":" + rectSum, value: annots.length };`,
                }),
            );
            return requireContext().preflight.recorder.capture(sample);
        }).run({ iterations: 6, warmupIterations: 1 });
        requireContext().preflight.recorder.digest('acrobat 50p annotation + bookmark walk');
    });
});
