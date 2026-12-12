import { layer } from '@effect/platform-node/NodeServices';
import { PhotoshopFixture } from '@rasm/testing/adobe/photoshop-fixture';
import { PhotoshopLease } from '@rasm/testing/adobe/photoshop-lease';
import { Preflight } from '@rasm/testing/adobe/preflight';
import { BenchEnvironment } from '@rasm/testing/bench/environment';
import { Effect, Option, Ref } from 'effect';
import { aroundAll, describe, expect, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

interface PhotoshopContext {
    readonly preflight: Effect.Success<ReturnType<typeof Preflight.acquire>>;
    readonly layersDoc: Effect.Success<ReturnType<typeof PhotoshopLease.open>>;
    readonly imagingDoc: Effect.Success<ReturnType<typeof PhotoshopLease.open>>;
}

// --- [STATE] ---------------------------------------------------------------------------

const state = Ref.makeUnsafe(Option.none<PhotoshopContext>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireContext = (): PhotoshopContext => state.pipe(Ref.getUnsafe, Option.getOrThrow);

const pixelBridgeBody = ({ size, bitDepth }: { readonly size: number; readonly bitDepth: 8 | 16 }): string =>
    `const bounds = { left: 0, top: 0, right: ${size}, bottom: ${size} };
const got = await imaging.getPixels({ documentID: doc.id, sourceBounds: bounds });
const src = await got.imageData.getData();
const maxVal = ${bitDepth === 16 ? 32_768 : 255};
const out = ${bitDepth === 16 ? 'new Uint16Array(src.length)' : 'new Uint8Array(src.length)'};
let h = 2166136261;
for (let i = 0; i < src.length; i += 4) {
  const r = Math.min(maxVal, (src[i] * 1.04) | 0);
  const g = Math.min(maxVal, (src[i + 1] * 0.98) | 0);
  const b = Math.min(maxVal, (src[i + 2] * 1.02) | 0);
  out[i] = r; out[i + 1] = g; out[i + 2] = b; out[i + 3] = src[i + 3];
  if ((i & 4092) === 0) { h = Math.imul(h ^ (r + g + b), 16777619) >>> 0; }
}
got.imageData.dispose();
const putImg = await imaging.createImageDataFromBuffer(out, { width: ${size}, height: ${size}, components: 4, colorSpace: "RGB", colorProfile: "sRGB IEC61966-2.1", chunkSize: out.length });
await imaging.putPixels({ documentID: doc.id, layerID: doc.layers[0].id, imageData: putImg, targetBounds: { left: 0, top: 0 } });
putImg.dispose();
const mpix = (${size} * ${size}) / 1e6;
return { digest: "px:${size}x${size}:${bitDepth}:" + h.toString(16), value: out.length, metrics: { mpix_per_op: mpix } };`;

const layerMutationBody = (mode: 'batched' | 'unbatched' | 'dom'): string =>
    ({
        batched: `const targets = doc.layers.slice(0, Math.min(64, doc.layers.length));
const cmds = [];
for (let pass = 0; pass < 100; pass++) {
  const layer = targets[pass % targets.length];
  cmds.push({ _obj: "set", _target: [{ _ref: "layer", _id: layer.id }], to: { _obj: "layer", opacity: { _unit: "percentUnit", _value: 25 + (pass % 70) }, mode: { _enum: "blendMode", _value: pass % 2 === 0 ? "normal" : "multiply" } } });
}
await action.batchPlay(cmds, {});
const sum = targets.reduce((acc, l) => acc + Math.round(l.opacity), 0);
return { digest: "layers:batched:" + doc.layers.length + ":" + sum, value: cmds.length };`,
        unbatched: `const targets = doc.layers.slice(0, Math.min(64, doc.layers.length));
for (let pass = 0; pass < 100; pass++) {
  const layer = targets[pass % targets.length];
  await action.batchPlay([{ _obj: "set", _target: [{ _ref: "layer", _id: layer.id }], to: { _obj: "layer", opacity: { _unit: "percentUnit", _value: 25 + (pass % 70) }, mode: { _enum: "blendMode", _value: pass % 2 === 0 ? "normal" : "multiply" } } }], {});
}
const sum = targets.reduce((acc, l) => acc + Math.round(l.opacity), 0);
return { digest: "layers:unbatched:" + doc.layers.length + ":" + sum, value: 100 };`,
        dom: `const targets = doc.layers.slice(0, Math.min(64, doc.layers.length));
for (let pass = 0; pass < 100; pass++) {
  const layer = targets[pass % targets.length];
  layer.opacity = 25 + (pass % 70);
}
const sum = targets.reduce((acc, l) => acc + Math.round(l.opacity), 0);
return { digest: "layers:dom:" + doc.layers.length + ":" + sum, value: 100 };`,
    })[mode];

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('photoshop imaging, batchPlay, rollback, and UxpPeer render', () => {
    aroundAll((runSuite) =>
        Effect.gen(function* () {
            const preflight = yield* Preflight.acquire('photoshop');
            const layersFixture = yield* PhotoshopFixture.build(preflight.session, 'layers2048');
            const imagingFixture = yield* PhotoshopFixture.build(preflight.session, 'imaging4096');
            const layersDoc = yield* PhotoshopLease.open(preflight.session, layersFixture.path);
            const imagingDoc = yield* PhotoshopLease.open(preflight.session, imagingFixture.path);
            expect(layersDoc.initialLayers).toBe(layersFixture.layers);
            expect(imagingDoc.initialLayers).toBe(imagingFixture.layers);
            yield* Ref.set(state, Option.some({ preflight, layersDoc, imagingDoc }));
            yield* Effect.promise(runSuite).pipe(Effect.ensuring(Ref.set(state, Option.none())));
            yield* preflight.recorder.flush();
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise),
    );

    it('separates 512px tile vs 4096px 16-bit HDR pixel bridge round-trips with suspendHistory rollback', async ({ bench }) => {
        const { layersDoc, imagingDoc } = requireContext();
        await bench.compare(
            bench('ps pixel-bridge 512x512 8bit (easy)', async () => {
                const { sample } = await Effect.runPromise(layersDoc.runRolledBack('Bench Pixel 512', pixelBridgeBody({ size: 512, bitDepth: 8 })));
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('ps pixel-bridge 4096x4096 16bit hdr (hard)', async () => {
                const { sample } = await Effect.runPromise(imagingDoc.runRolledBack('Bench Pixel 4096', pixelBridgeBody({ size: 4096, bitDepth: 16 })));
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 6, warmupIterations: 1 },
        );
        requireContext().preflight.recorder.digest('ps pixel-bridge 512x512 8bit (easy)');
        requireContext().preflight.recorder.digest('ps pixel-bridge 4096x4096 16bit hdr (hard)');
        requireContext().preflight.recorder.sensitivity({ easy: 'ps pixel-bridge 512x512 8bit (easy)', hard: 'ps pixel-bridge 4096x4096 16bit hdr (hard)', minRatio: 4 });
    });

    it('enforces imageData.dispose() phys_footprint leak slope ceiling across 25 cycles', async ({ bench }) => {
        const { imagingDoc } = requireContext();
        await bench('ps imaging dispose leak guard 25-cycle', async () => {
            const sample = await Effect.runPromise(imagingDoc.measureDisposalLeak({ cycles: BenchEnvironment.isSmoke() ? 3 : 25, tileSize: 512 }));
            return requireContext().preflight.recorder.capture(sample);
        }).run({ iterations: 6, warmupIterations: 0 });
        requireContext().preflight.recorder.digest('ps imaging dispose leak guard 25-cycle');
    });

    it('compares batched batchPlay vs unbatched batchPlay vs DOM opacity mutations over 100 ops', async ({ bench }) => {
        const { layersDoc } = requireContext();
        await bench.compare(
            bench('ps 100-layer-ops batched batchPlay (easy)', async () => {
                const { sample } = await Effect.runPromise(layersDoc.runRolledBack('Bench Batched', layerMutationBody('batched')));
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('ps 100-layer-ops unbatched batchPlay (hard)', async () => {
                const { sample } = await Effect.runPromise(layersDoc.runRolledBack('Bench Unbatched', layerMutationBody('unbatched')));
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('ps 100-layer-ops dom loop (anti-pattern)', async () => {
                const { sample } = await Effect.runPromise(layersDoc.runRolledBack('Bench DOM', layerMutationBody('dom')));
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 6, warmupIterations: 1 },
        );
        requireContext().preflight.recorder.digest('ps 100-layer-ops batched batchPlay (easy)');
        requireContext().preflight.recorder.digest('ps 100-layer-ops unbatched batchPlay (hard)');
        requireContext().preflight.recorder.digest('ps 100-layer-ops dom loop (anti-pattern)');
        requireContext().preflight.recorder.sensitivity({ easy: 'ps 100-layer-ops batched batchPlay (easy)', hard: 'ps 100-layer-ops unbatched batchPlay (hard)', minRatio: 2 });
    });

    it('isolates executeAsModal + suspendHistory rollback overhead against bare multiGet', async ({ bench }) => {
        const { preflight, layersDoc } = requireContext();
        await bench.compare(
            bench('ps read-only multiGet 64 layers', async () => {
                const { sample } = await Effect.runPromise(
                    preflight.session.executeTimed({
                        body: `const { action } = require("photoshop");
const [reply] = await action.batchPlay([{ _obj: "multiGet", _target: { _ref: "document", _id: ${layersDoc.id} }, extendedReference: [["layerID", "name", "visible"], { _obj: "layer", index: 1, count: -1 }], options: { failOnMissingProperty: false, failOnMissingElement: false } }], {});
const count = reply.list ? reply.list.length : 0;
return { digest: "multiget:" + count, value: count };`,
                    }),
                );
                return requireContext().preflight.recorder.capture(sample);
            }),
            bench('ps modal + suspendHistory rollback envelope', async () => {
                const { sample } = await Effect.runPromise(
                    layersDoc.runRolledBack(
                        'Bench Modal Rollback',
                        'const layer = doc.layers[0]; const prior = layer.name; layer.name = prior + "_bench"; if (layer.name === prior) throw new Error("Mutation not applied"); return { digest: "modal:" + doc.layers.length + ":" + prior, value: doc.layers.length };',
                        'doc.layers[0].name',
                    ),
                );
                return requireContext().preflight.recorder.capture(sample);
            }),
            { iterations: 8, warmupIterations: 2 },
        );
        requireContext().preflight.recorder.digest('ps read-only multiGet 64 layers');
        requireContext().preflight.recorder.digest('ps modal + suspendHistory rollback envelope');
    });

    it('benchmarks Atelier UxpPeer.Render full-document PNG export', async ({ bench }) => {
        const { preflight, layersDoc } = requireContext();
        await bench('ps atelier UxpPeer.Render document png', async () => {
            const rendered = await Effect.runPromise(preflight.session.renderObject(`/document[@id=${layersDoc.id}]`));
            return requireContext().preflight.recorder.capture(rendered.sample);
        }).run({ iterations: 6, warmupIterations: 1 });
        requireContext().preflight.recorder.digest('ps atelier UxpPeer.Render document png');
    });
});
