import { join } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Effect, FileSystem, Formatter, Number, Record, Schema, String, UndefinedOr } from 'effect';
import { Hex } from 'effect/encoding';
import { AtelierSession } from '#/session';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED = 42;
const MAX_FOOTPRINT_SLOPE_BYTES = 524_288;
const DEPTHS = { EIGHT: { max: 255, buffer: 'Uint8Array' }, SIXTEEN: { max: 32_768, buffer: 'Uint16Array' } } as const;
const PHOTOSHOP = {
    layers: { width: 2048, height: 2048, bits: 'EIGHT', layers: 64 },
    imaging: { width: 4096, height: 4096, bits: 'SIXTEEN', layers: 4 },
} as const;
const INDESIGN = {
    editorial10p: { pages: 10, framesPerPage: 10, tables: 8, words: 60 },
    editorial50p: { pages: 50, framesPerPage: 10, tables: 40, words: 100 },
} as const;
const ILLUSTRATOR = {
    cad500: { layers: 12, paths: 500, width: 1600, height: 1200 },
    cad4000: { layers: 12, paths: 4000, width: 2400, height: 1800 },
} as const;
const ACROBAT = { pages: 50, rows: 10, annotations: 5, title: 'Rasm benchmark form' } as const;
const SAVEPOINTS = {
    fast: { undo: 'FAST_ENTIRE_SCRIPT', redraw: false },
    redrawn: { undo: 'ENTIRE_SCRIPT', redraw: true },
} as const;
const WORDS = ['architecture', 'editorial', 'typography', 'baseline', 'grid', 'layout', 'معماری', 'طراحی', 'صفحه‌آرایی', 'حروفچینی'];
const PDF_X4 = '[PDF/X-4:2008]';
const ACTION = { set: 'RasmBenchSet', action: 'RasmBenchSelectAll', event: 'ai_select_all', label: 'Select All' } as const;
const LAYER_OPS = {
    batched: 'await action.batchPlay(Array.from({ length: 100 }, (_, pass) => set(pass)), {});',
    unbatched: 'for (let pass = 0; pass < 100; pass++) await action.batchPlay([set(pass)], {});',
    dom: `for (let pass = 0; pass < 100; pass++) {
  const layer = targets[pass % targets.length];
  layer.opacity = 25 + (pass % 70);
  layer.blendMode = pass % 2 === 0 ? constants.BlendMode.NORMAL : constants.BlendMode.MULTIPLY;
}`,
} as const;
const FRAMES = {
    bulk: `const frames = doc.textFrames.everyItem();
const ids = frames.id;
frames.nonprinting = false;`,
    indexed: `const ids = Array.from({ length: doc.textFrames.length }, (_, index) => {
  const frame = doc.textFrames.item(index);
  frame.nonprinting = false;
  return frame.id;
});`,
} as const;
const REFLOW = `app.findGrepPreferences = NothingEnum.NOTHING;
app.changeGrepPreferences = NothingEnum.NOTHING;
app.findGrepPreferences.findWhat = ${Formatter.formatJson(/\b(?<term>architecture|editorial|typography)\b/u.source)};
app.changeGrepPreferences.changeTo = "$1";
app.changeGrepPreferences.pointSize = 11;
const hits = doc.findGrep();
doc.changeGrep();
doc.recompose();
return "grep:" + doc.pages.length + ":" + hits.length;`;
const TRANSFORM = `var matrix = app.getRotationMatrix(15);
var sum = 0;
for (var index = 0; index < doc.pathItems.length; index++) {
  var item = doc.pathItems[index];
  item.transform(matrix, true, false, false, false, 1, Transformation.CENTER);
  var bounds = item.geometricBounds;
  sum += Math.round(bounds[0] + bounds[2]);
}
return "transform:" + doc.pathItems.length + ":" + sum;`;
const FORM_UPDATE = {
    delayed: `this.delay = true;
var updated = 0;
var written = 0;
try {
  for (var page = 1; page <= this.numPages; page++) {
    var kids = this.getField("Page" + (page < 10 ? "0" + page : page)).getArray();
    for (var kid = 0; kid < kids.length; kid++) {
      var next = "v_" + kids[kid].name;
      kids[kid].value = next;
      updated++;
      written += next.length;
    }
  }
} finally {
  this.delay = false;
}
return "form:" + updated + ":" + written;`,
    naive: `var updated = 0;
var written = 0;
for (var index = 0; index < this.numFields; index++) {
  var field = this.getField(this.getNthFieldName(index));
  if (field.type === "text") {
    var next = "v_" + field.name;
    field.value = next;
    updated++;
    written += next.length;
  }
}
return "form:" + updated + ":" + written;`,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Done = Schema.Literal(true);
const Reported = Schema.Struct({ digest: Schema.Literals(['closed', 'reset']) });
const Built = Schema.Struct({ id: Schema.Int, source: Schema.Int, scratch: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const aiaName = (key: string, text: string, depth: number) => {
    const hex = Hex.encode(text);
    const indent = '\t'.repeat(depth);
    return [`${indent}/${key} [ ${hex.length / 2}`, `${indent}\t${hex}`, `${indent}]`];
};

const photoshop = (id: number, work: string) => `const { app, action, imaging, constants } = require("photoshop");
const doc = app.documents.find((item) => item.id === ${id});
const start = Date.now();
const digest = await (async () => {
${work}
})();
return { hostMs: Date.now() - start, digest };`;

const pixels = ({ source, scratch }: { readonly source: number; readonly scratch: number }, size: number, { max, buffer }: (typeof DEPTHS)[keyof typeof DEPTHS]) => `const read = await imaging.getPixels({ documentID: doc.id, layerID: ${source}, sourceBounds: { left: 0, top: 0, right: ${size}, bottom: ${size} } });
const input = await read.imageData.getData({ chunky: true });
await read.imageData.dispose();
const output = new ${buffer}(input.length);
let hash = 2166136261;
for (let index = 0; index < input.length; index += 4) {
  output[index] = Math.min(${max}, (input[index] * 1.04) | 0);
  output[index + 1] = Math.min(${max}, (input[index + 1] * 0.98) | 0);
  output[index + 2] = Math.min(${max}, (input[index + 2] * 1.02) | 0);
  output[index + 3] = input[index + 3];
  hash = (index & 4092) === 0 ? Math.imul(hash ^ (output[index] + output[index + 1] + output[index + 2]), 16777619) >>> 0 : hash;
}
const written = await imaging.createImageDataFromBuffer(output, { width: ${size}, height: ${size}, components: 4, chunky: true, colorSpace: "RGB", colorProfile: "sRGB IEC61966-2.1" });
await imaging.putPixels({ documentID: doc.id, layerID: ${scratch}, imageData: written, targetBounds: { left: 0, top: 0, right: ${size}, bottom: ${size} } });
await written.dispose();
return "pixels:${size}:" + hash.toString(16);`;

const inDesign = (id: number, work: string, savepoint?: (typeof SAVEPOINTS)[keyof typeof SAVEPOINTS]) =>
    UndefinedOr.match(savepoint, {
        onUndefined: () => `const { app, ExportFormat } = require("indesign");
const doc = app.documents.itemByID(${id});
const start = Date.now();
const digest = (() => {
${work}
})();
return { hostMs: Date.now() - start, digest };`,
        onDefined: ({ undo, redraw }) => `const { app, NothingEnum, ScriptLanguage, UndoModes } = require("indesign");
const doc = app.documents.itemByID(${id});
const priorRedraw = app.scriptPreferences.enableRedraw;
const steps = doc.undoHistory.length;
const outcome = { hostMs: 0, digest: "" };
app.scriptPreferences.enableRedraw = ${redraw};
try {
  app.doScript(() => {
    const start = Date.now();
    outcome.digest = (() => {
${work}
    })();
    outcome.hostMs = Date.now() - start;
  }, ScriptLanguage.UXPSCRIPT, [], UndoModes.${undo}, "Rasm bench savepoint");
} finally {
  app.scriptPreferences.enableRedraw = priorRedraw;
  if (doc.undoHistory.length > steps) doc.undo();
}
return outcome;`,
    });

const illustrator = (name: string, work: string) => `var doc = app.documents.getByName(${Formatter.formatJson(name)});
doc.activate();
$.hiresTimer;
var digest = (function () {
${work}
})();
return { hostMs: $.hiresTimer / 1000, digest: digest };`;

const select = (command: string) => `doc.selection = null;
${command}
var count = doc.selection.length;
doc.selection = null;
if (count !== doc.pathItems.length) throw new Error("selected " + count + " of " + doc.pathItems.length + " paths");
return "selection:" + count;`;

const acrobat = (work: string) => `var doc = app.activeDocs.filter(function (item) { return item.info.Title === ${Formatter.formatJson(ACROBAT.title)}; })[0];
if (!doc) throw new Error(${Formatter.formatJson(`no open document titled ${ACROBAT.title}`)});
var start = Date.now();
var digest = (function () {
${work}
}).call(doc);
return { hostMs: Date.now() - start, digest: digest };`;

const caro = (count: number) => `var limit = Math.min(${count}, this.numFields);
var hash = 2166136261;
for (var index = 0; index < limit; index++) {
  var name = this.getNthFieldName(index);
  var value = String(this.getField(name).valueAsString);
  hash = Math.imul(hash ^ (name.length * 31 + value.length), 16777619) >>> 0;
}
return "caro:" + limit + ":" + hash.toString(16);`;

const exported = (fs: FileSystem.FileSystem, file: string, valid: (text: string) => boolean) => ({
    before: fs.remove(file, { force: true }),
    after: fs.readFileString(file).pipe(
        Effect.filterOrFail(valid, () => BenchmarkError.of({ _tag: 'Refused', detail: `${file} holds no valid export` }, file)),
        Effect.andThen(fs.remove(file)),
    ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const suites = {
    photoshop: {
        application: UxpManifest.hosts.PS.product,
        measure: Effect.gen(function* () {
            const session = yield* AtelierSession;
            const open = ({ width, height, bits, layers }: (typeof PHOTOSHOP)[keyof typeof PHOTOSHOP]) =>
                Effect.acquireRelease(
                    session.run(
                        `const { app, action, imaging, constants } = require("photoshop");
const doc = await app.createDocument({ width: ${width}, height: ${height}, resolution: 72, mode: constants.NewDocumentMode.RGB, fill: constants.DocumentFill.TRANSPARENT, profile: "sRGB IEC61966-2.1" });
doc.bitsPerChannel = constants.BitsPerChannelType.${bits};
const tile = 512;
const pixels = new ${DEPTHS[bits].buffer}(tile * tile * 4);
let seed = ${SEED};
for (let index = 0; index < pixels.length; index += 4) {
  seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
  pixels[index] = (seed >>> 16) % ${DEPTHS[bits].max};
  pixels[index + 1] = ((index / 4) * 17) % ${DEPTHS[bits].max};
  pixels[index + 2] = seed % ${DEPTHS[bits].max};
  pixels[index + 3] = ${DEPTHS[bits].max};
}
const image = await imaging.createImageDataFromBuffer(pixels, { width: tile, height: tile, components: 4, chunky: true, colorSpace: "RGB", colorProfile: "sRGB IEC61966-2.1" });
const source = doc.layers[0];
for (let top = 0; top < ${height}; top += tile) {
  for (let left = 0; left < ${width}; left += tile) {
    await imaging.putPixels({ documentID: doc.id, layerID: source.id, imageData: image, targetBounds: { left, top, right: left + tile, bottom: top + tile } });
  }
}
await image.dispose();
await action.batchPlay(Array.from({ length: ${layers - 1} }, (_, index) => ({ _obj: "make", _target: [{ _ref: "layer" }], using: { _obj: "layer", name: "Layer_" + String(index + 1).padStart(3, "0"), opacity: { _unit: "percentUnit", _value: 40 + ((index + 1) % 60) } } })), {});
if (doc.layers.length !== ${layers}) throw new Error("built " + doc.layers.length + " of ${layers} layers");
return { id: doc.id, source: source.id, scratch: doc.layers[0].id };`,
                        Built,
                    ),
                    ({ id }) => session.run(`const { app } = require("photoshop");\nawait app.documents.find((item) => item.id === ${id}).closeWithoutSaving();\nreturn true;`, Done).pipe(Effect.orDie),
                );
            const layered = yield* open(PHOTOSHOP.layers);
            const imaged = yield* open(PHOTOSHOP.imaging);
            return yield* session.measure([
                { name: 'ps pixel bridge 512px 8-bit', probe: session.sample(photoshop(layered.id, pixels(layered, 512, DEPTHS[PHOTOSHOP.layers.bits]))) },
                { name: 'ps pixel bridge 4096px 16-bit', probe: session.sample(photoshop(imaged.id, pixels(imaged, 4096, DEPTHS[PHOTOSHOP.imaging.bits]))) },
                {
                    name: 'ps imageData dispose 512px',
                    probe: Effect.all(
                        Array.makeBy(session.plan.cycles, () =>
                            Effect.all({
                                sample: session.sample(
                                    photoshop(
                                        imaged.id,
                                        `const read = await imaging.getPixels({ documentID: doc.id, layerID: ${imaged.source}, sourceBounds: { left: 0, top: 0, right: 512, bottom: 512 } });
try {
  const data = await read.imageData.getData({ chunky: true });
  return "dispose:" + data.length + ":" + data[0] + ":" + data[data.length - 1];
} finally {
  await read.imageData.dispose();
}`,
                                    ),
                                ),
                                footprint: session.footprint,
                            }),
                        ),
                    ).pipe(
                        Effect.map((cycles) => {
                            const slopes = Array.sort(
                                Array.flatMap(cycles, (earlier, start) => Array.map(cycles.slice(start + 1), (later, offset) => (later.footprint - earlier.footprint) / (offset + 1))),
                                Number.Order,
                            );
                            return { cycles, digests: Array.dedupe(Array.map(cycles, ({ sample }) => sample.digest)), slope: ((slopes[Math.floor((slopes.length - 1) / 2)] ?? 0) + (slopes[Math.ceil((slopes.length - 1) / 2)] ?? 0)) / 2 };
                        }),
                        Effect.filterOrFail(
                            ({ slope }) => slope <= MAX_FOOTPRINT_SLOPE_BYTES,
                            ({ slope }) => BenchmarkError.of({ _tag: 'Refused', detail: `imageData.dispose() grows the Photoshop footprint ${Math.round(slope)} bytes per cycle` }, 'photoshop'),
                        ),
                        Effect.filterOrFail(
                            ({ digests }) => digests.length === 1,
                            ({ digests }) => BenchmarkError.of({ _tag: 'Refused', detail: 'disposal cycles read unequal pixels', findings: digests }, 'photoshop'),
                        ),
                        Effect.map(({ cycles, digests, slope }) => ({
                            metrics: {
                                wall_ms: Number.sumAll(Array.map(cycles, ({ sample }) => sample.metrics.wall_ms ?? 0)),
                                host_ms: Number.sumAll(Array.map(cycles, ({ sample }) => sample.metrics.host_ms ?? 0)),
                                phys_footprint_slope_bytes: slope,
                            },
                            digest: `cycles:${cycles.length}:${digests.join(',')}`,
                        })),
                    ),
                },
                ...Array.map(Record.toEntries(LAYER_OPS), ([variant, work]) => ({
                    name: `ps 100 layer ops ${variant}`,
                    probe: session.sample(
                        photoshop(
                            layered.id,
                            `const targets = doc.layers.slice(0, 64);
const set = (pass) => ({ _obj: "set", _target: [{ _ref: "layer", _id: targets[pass % targets.length].id }], to: { _obj: "layer", opacity: { _unit: "percentUnit", _value: 25 + (pass % 70) }, mode: { _enum: "blendMode", _value: pass % 2 === 0 ? "normal" : "multiply" } } });
${work}
return "layers:" + targets.length + ":" + targets.map((layer) => Math.round(layer.opacity) + layer.blendMode).join(",");`,
                        ),
                    ),
                    agrees: 'layer ops',
                })),
                {
                    name: 'ps multiGet 64 layers',
                    probe: session.sample(
                        photoshop(
                            layered.id,
                            `const [reply] = await action.batchPlay([{ _obj: "multiGet", _target: { _ref: "document", _id: doc.id }, extendedReference: [["layerID", "name", "visible"], { _obj: "layer", index: 1, count: -1 }], options: { failOnMissingProperty: false, failOnMissingElement: false } }], {});
return "multiget:" + reply.list.length;`,
                        ),
                    ),
                },
                { name: 'ps render document', probe: session.render(`/document[@id=${layered.id}]`) },
            ]);
        }),
    },
    indesign: {
        application: UxpManifest.hosts.ID.product,
        measure: Effect.gen(function* () {
            const session = yield* AtelierSession;
            const fs = yield* FileSystem.FileSystem;
            const pdf = join(yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-bench-indesign-' }), 'editorial10p.pdf');
            const open = ({ pages, framesPerPage, tables, words }: (typeof INDESIGN)[keyof typeof INDESIGN]) =>
                Effect.acquireRelease(
                    session.run(
                        `const { app } = require("indesign");
const words = ${Formatter.formatJson(WORDS)};
const priorRedraw = app.scriptPreferences.enableRedraw;
app.scriptPreferences.enableRedraw = false;
try {
  const doc = app.documents.add(false);
  doc.documentPreferences.pagesPerDocument = ${pages};
  const styles = Array.from({ length: 12 }, (_, index) => doc.paragraphStyles.add({ name: "BenchStyle_" + String(index + 1).padStart(2, "0"), pointSize: 9 + ((index + 1) % 5) }));
  let seed = ${SEED};
  doc.pages.everyItem().getElements().forEach((page, pageIndex) => {
    for (let frameIndex = 0; frameIndex < ${framesPerPage}; frameIndex++) {
      const top = 36 + frameIndex * 68;
      const left = 36 + (frameIndex % 2) * 260;
      const frame = page.textFrames.add({ geometricBounds: [top, left, top + 58, left + 240] });
      frame.contents = Array.from({ length: ${words} }, () => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return words[seed % words.length];
      }).join(" ");
      frame.parentStory.paragraphs.everyItem().appliedParagraphStyle = styles[(pageIndex + frameIndex) % styles.length];
    }
  });
  for (let table = 0; table < ${tables}; table++) {
    doc.textFrames.item(table % doc.textFrames.length).insertionPoints.lastItem().tables.add({ bodyRowCount: 3, columnCount: 3 });
  }
  if (doc.textFrames.length !== ${pages * framesPerPage}) throw new Error("built " + doc.textFrames.length + " of ${pages * framesPerPage} text frames");
  return doc.id;
} finally {
  app.scriptPreferences.enableRedraw = priorRedraw;
}`,
                        Schema.Int,
                    ),
                    (id) => session.run(`const { app, SaveOptions } = require("indesign");\napp.documents.itemByID(${id}).close(SaveOptions.NO);\nreturn true;`, Done).pipe(Effect.orDie),
                );
            const small = yield* open(INDESIGN.editorial10p);
            const large = yield* open(INDESIGN.editorial50p);
            return yield* session.measure([
                ...Array.map(Record.toEntries(FRAMES), ([variant, work]) => ({
                    name: `id 500 frames ${variant}`,
                    probe: session.sample(inDesign(large, `${work}\nreturn "frames:" + ids.length + ":" + ids.reduce((sum, id) => (sum + id) | 0, 0);`, SAVEPOINTS.fast)),
                    agrees: 'frames',
                })),
                { name: 'id 10p grep reflow without redraw', probe: session.sample(inDesign(small, REFLOW, SAVEPOINTS.fast)) },
                { name: 'id 50p grep reflow with redraw', probe: session.sample(inDesign(large, REFLOW, SAVEPOINTS.redrawn)) },
                {
                    name: 'id 50p preflight and world-ready composer',
                    probe: session.sample(
                        inDesign(
                            large,
                            `const check = app.preflightProcesses.add(doc, app.preflightProfiles.item(0));
const findings = (() => {
  try {
    check.waitForProcess();
    return check.aggregatedResults[2].length;
  } finally {
    check.remove();
  }
})();
const overset = doc.stories.everyItem().getElements().filter((story) => story.overflows).length;
doc.stories.everyItem().paragraphs.everyItem().composer = "Adobe World-Ready Paragraph Composer";
doc.recompose();
return "preflight:" + findings + ":" + overset + ":" + doc.stories.length;`,
                            SAVEPOINTS.fast,
                        ),
                    ),
                },
                {
                    name: 'id 100 frame bounds',
                    probe: session.sample(
                        inDesign(
                            large,
                            `const bounds = doc.textFrames.everyItem().getElements().slice(0, 100).map((frame) => frame.geometricBounds);
if (bounds.length !== 100) throw new Error("read " + bounds.length + " of 100 text frames");
return "inspect:" + bounds.length + ":" + bounds.reduce((sum, [top, , bottom]) => sum + Math.round(top + bottom), 0);`,
                        ),
                    ),
                },
                {
                    name: 'id 10p pdf/x-4 export',
                    probe: session.sample(
                        inDesign(
                            small,
                            `const preset = app.pdfExportPresets.itemByName(${Formatter.formatJson(PDF_X4)});
if (!preset.isValid) throw new Error(${Formatter.formatJson(`missing PDF export preset ${PDF_X4}`)});
doc.exportFile(ExportFormat.PDF_TYPE, ${Formatter.formatJson(pdf)}, false, preset);
return "pdfx4:" + doc.pages.length;`,
                        ),
                    ),
                    ...exported(fs, pdf, String.startsWith('%PDF-')),
                },
            ]);
        }),
    },
    illustrator: {
        application: UxpManifest.hosts.AI.product,
        measure: Effect.gen(function* () {
            const session = yield* AtelierSession;
            const fs = yield* FileSystem.FileSystem;
            const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-bench-illustrator-' });
            const svg = join(scratch, 'cad4000.svg');
            const actions = join(scratch, `${ACTION.set}.aia`);
            yield* fs.writeFileString(
                actions,
                [
                    '/version 3',
                    ...aiaName('name', ACTION.set, 0),
                    '/isOpen 1',
                    '/actionCount 1',
                    '/action-1 {',
                    ...aiaName('name', ACTION.action, 1),
                    '\t/keyIndex 0',
                    '\t/colorIndex 0',
                    '\t/isOpen 1',
                    '\t/eventCount 1',
                    '\t/event-1 {',
                    '\t\t/useRulersIn1stQuadrant 0',
                    `\t\t/internalName (${ACTION.event})`,
                    ...aiaName('localizedName', ACTION.label, 2),
                    '\t\t/isOpen 0',
                    '\t\t/isOn 1',
                    '\t\t/hasDialog 0',
                    '\t\t/parameterCount 0',
                    '\t}',
                    '}',
                    '',
                ].join('\n'),
            );
            const open = ({ layers, paths, width, height }: (typeof ILLUSTRATOR)[keyof typeof ILLUSTRATOR]) =>
                Effect.acquireRelease(
                    session.run(
                        `var doc = app.documents.add(DocumentColorSpace.RGB, ${width}, ${height});
for (var layer = 1; layer < ${layers}; layer++) doc.layers.add().name = "CAD_Layer_" + layer;
var seed = ${SEED};
for (var index = 0; index < ${paths}; index++) {
  seed = (seed * 1664525 + 1013904223) % 4294967296;
  var item = doc.layers[index % ${layers}].pathItems.rectangle(50 + (Math.floor(seed / 256) % ${height - 100}), 20 + (seed % ${width - 100}), 24 + (index % 40), 18 + (index % 30));
  item.stroked = true;
  item.filled = index % 2 === 0;
}
if (doc.pathItems.length !== ${paths}) throw new Error("built " + doc.pathItems.length + " of ${paths} paths");
return doc.name;`,
                        Schema.NonEmptyString,
                    ),
                    (name) => session.run(`app.documents.getByName(${Formatter.formatJson(name)}).close(SaveOptions.DONOTSAVECHANGES);\nreturn true;`, Done).pipe(Effect.orDie),
                ).pipe(Effect.map((name) => ({ name, undo: session.run(`app.documents.getByName(${Formatter.formatJson(name)}).activate();\napp.undo();\nreturn true;`, Done) })));
            const loaded = Effect.acquireRelease(session.run(`app.loadAction(new File(${Formatter.formatJson(actions)}));\nreturn true;`, Done), () => session.run(`app.unloadAction(${Formatter.formatJson(ACTION.set)}, "");\nreturn true;`, Done).pipe(Effect.orDie));
            return yield* Effect.all([
                open(ILLUSTRATOR.cad500).pipe(
                    Effect.flatMap(({ name, undo }) => session.measure([{ name: 'ai transform 500 paths', probe: session.sample(illustrator(name, TRANSFORM)), after: undo }])),
                    Effect.scoped,
                ),
                Effect.all([open(ILLUSTRATOR.cad4000), loaded]).pipe(
                    Effect.flatMap(([{ name, undo }]) =>
                        session.measure([
                            {
                                name: 'ai 2000 path bounds',
                                probe: session.sample(
                                    illustrator(
                                        name,
                                        `var sum = 0;
for (var index = 0; index < 2000; index++) {
  var bounds = doc.pathItems[index].geometricBounds;
  sum += Math.round(bounds[0] + bounds[1] + bounds[2] + bounds[3]);
}
return "bounds:2000:" + sum;`,
                                    ),
                                ),
                            },
                            { name: 'ai select all through action', probe: session.sample(illustrator(name, select(`app.doScript(${Formatter.formatJson(ACTION.action)}, ${Formatter.formatJson(ACTION.set)}, false);`))), agrees: 'selection' },
                            { name: 'ai select all through menu', probe: session.sample(illustrator(name, select('app.executeMenuCommand("selectall");'))), agrees: 'selection' },
                            { name: 'ai transform 4000 paths', probe: session.sample(illustrator(name, TRANSFORM)), after: undo },
                            {
                                name: 'ai 12 layer visibility toggle',
                                probe: session.sample(
                                    illustrator(
                                        name,
                                        `for (var index = 0; index < doc.layers.length; index++) doc.layers[index].visible = index % 2 === 0;
for (var shown = 0; shown < doc.layers.length; shown++) doc.layers[shown].visible = true;
return "layers:" + doc.layers.length;`,
                                    ),
                                ),
                            },
                            {
                                name: 'ai 4000 path svg export',
                                probe: session.sample(
                                    illustrator(
                                        name,
                                        `var options = new ExportOptionsSVG();
options.embedRasterImages = false;
doc.exportFile(new File(${Formatter.formatJson(svg)}), ExportType.SVG, options);
return "svg:" + doc.pathItems.length;`,
                                    ),
                                ),
                                ...exported(fs, svg, String.includes('<svg')),
                            },
                        ]),
                    ),
                    Effect.scoped,
                ),
            ]).pipe(Effect.map(Array.flatten));
        }),
    },
    acrobat: {
        application: 'com.adobe.Acrobat.Pro',
        measure: Effect.gen(function* () {
            const session = yield* AtelierSession;
            yield* Effect.acquireRelease(
                session.run(
                    `var pad = function (value) { return value < 10 ? "0" + value : String(value); };
var doc = app.newDoc();
doc.info.Title = ${Formatter.formatJson(ACROBAT.title)};
doc.disclosed = true;
for (var added = 1; added < ${ACROBAT.pages}; added++) doc.newPage();
for (var page = 0; page < ${ACROBAT.pages}; page++) {
  for (var row = 0; row < ${ACROBAT.rows}; row++) {
    var field = doc.addField("Page" + pad(page + 1) + ".Row" + pad(row + 1) + ".Col01", "text", page, [72, 740 - row * 64, 360, 716 - row * 64]);
    field.defaultValue = "seed_${SEED}_p" + pad(page + 1) + "_r" + pad(row + 1);
    field.value = field.defaultValue;
  }
  for (var note = 0; note < ${ACROBAT.annotations}; note++) doc.addAnnot({ type: "Text", page: page, rect: [400, 740 - note * 120, 424, 716 - note * 120], contents: "note " + (note + 1) });
  doc.bookmarkRoot.createChild("Page " + (page + 1), "this.pageNum = " + page, page);
}
if (doc.numPages !== ${ACROBAT.pages}) throw new Error("built " + doc.numPages + " of ${ACROBAT.pages} pages");
return doc.numFields;`,
                    Schema.Int.check(Schema.isGreaterThanOrEqualTo(ACROBAT.pages * ACROBAT.rows)),
                ),
                () => session.run(acrobat('this.closeDoc(true);\nreturn "closed";'), Reported).pipe(Effect.orDie),
            );
            const reset = session.run(acrobat('this.resetForm();\nreturn "reset";'), Reported);
            return yield* session.measure([
                { name: 'acrobat caro membrane 10 fields', probe: session.sample(acrobat(caro(10))) },
                { name: 'acrobat caro membrane 500 fields', probe: session.sample(acrobat(caro(ACROBAT.pages * ACROBAT.rows))) },
                ...Array.map(Record.toEntries(FORM_UPDATE), ([variant, work]) => ({ name: `acrobat 500 field update ${variant}`, probe: session.sample(acrobat(work)), after: reset, agrees: 'form update' })),
                {
                    name: 'acrobat 50p annotation and bookmark walk',
                    probe: session.sample(
                        acrobat(`this.syncAnnotScan();
var annots = this.getAnnots({ nSortBy: ANSB_Page }) || [];
var sum = 0;
for (var index = 0; index < annots.length; index++) {
  var rect = annots[index].rect;
  sum += Math.round(rect[0] + rect[1] + rect[2] + rect[3]);
}
var count = function (node) {
  var kids = node.children || [];
  var total = 0;
  for (var kid = 0; kid < kids.length; kid++) total += 1 + count(kids[kid]);
  return total;
};
return "walk:" + annots.length + ":" + count(this.bookmarkRoot) + ":" + sum;`),
                    ),
                },
            ]);
        }),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
