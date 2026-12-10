import { pathToFileURL } from 'node:url';
import { Effect, Formatter } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';
import { FixtureCache } from '#/adobe/fixture-cache';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED = 42;
const PHOTOSHOP_SPECS = {
    layers2048: { width: 2048, height: 2048, depth: 8, layers: 64, groups: 8, seed: SEED },
    imaging4096: { width: 4096, height: 4096, depth: 16, layers: 4, groups: 1, seed: SEED },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const PhotoshopFixture = {
    build: Effect.fn('PhotoshopFixture.build')(function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, kind: keyof typeof PHOTOSHOP_SPECS) {
        const spec = PHOTOSHOP_SPECS[kind];
        const outPath = yield* FixtureCache.build(kind, {
            extension: 'psd',
            spec: { ...spec, generator: 2 },
            build: (target) =>
                session.execute(
                    `const { app, core, action, imaging, constants } = require("photoshop");
const { localFileSystem } = require("uxp").storage;
const spec = ${Formatter.formatJson(spec)};
return await core.executeAsModal(async () => {
  const doc = await app.createDocument({ width: spec.width, height: spec.height, resolution: 72, mode: constants.NewDocumentMode.RGB, fill: constants.DocumentFill.WHITE, profile: "sRGB IEC61966-2.1" });
  try {
  if (spec.depth === 16) await action.batchPlay([{ _obj: "convertMode", depth: 16, merge: false }], {});
  const tile = 512; const channels = 4; const pixelCount = tile * tile * channels;
  const pixels = spec.depth === 16 ? new Uint16Array(pixelCount) : new Uint8Array(pixelCount);
  let state = spec.seed;
  for (let i = 0; i < pixelCount; i += 4) {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    pixels[i] = spec.depth === 16 ? (state >>> 16) & 0x7fff : state >>> 24;
    pixels[i + 1] = spec.depth === 16 ? ((i / 4) * 17) & 0x7fff : (i / 4) & 0xff;
    pixels[i + 2] = spec.depth === 16 ? state & 0x7fff : (state >>> 8) & 0xff;
    pixels[i + 3] = spec.depth === 16 ? 32768 : 255;
  }
  const img = await imaging.createImageDataFromBuffer(pixels, { width: tile, height: tile, components: 4, colorSpace: "RGB", colorProfile: "sRGB IEC61966-2.1", chunkSize: tile * tile * channels });
  try {
  for (let ty = 0; ty < spec.height; ty += tile) { for (let tx = 0; tx < spec.width; tx += tile) { await imaging.putPixels({ documentID: doc.id, layerID: doc.layers[0].id, imageData: img, targetBounds: { left: tx, top: ty } }); } }
  } finally { img.dispose(); }
  const creates = []; for (let i = 1; i < spec.layers; i++) { creates.push({ _obj: "make", _target: [{ _ref: "layer" }], using: { _obj: "layer", name: "Layer_" + String(i).padStart(3, "0"), opacity: { _unit: "percentUnit", _value: 40 + (i % 60) } } }); }
  if (creates.length > 0) await action.batchPlay(creates, {});
  const dirEntry = await localFileSystem.getEntryWithUrl(${Formatter.formatJson(pathToFileURL(target.folder).href)});
  const fileEntry = await dirEntry.createFile(${Formatter.formatJson(`${kind}.psd`)}, { overwrite: true });
  await doc.saveAs.psd(fileEntry, { alphaChannels: true, layers: true }, true);
  const count = doc.layers.length;
  return { count };
  } finally { await doc.closeWithoutSaving(); }
}, { commandName: "Bench Build PSD Fixture" });`,
                ),
        });
        return { path: outPath, ...spec };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhotoshopFixture };
