import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Effect, Formatter, Schema } from 'effect';
import { openAtelierSession } from '#/session';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS = 100;
const SPREAD = { pages: 50, rows: 10 } as const;
const SPREAD_ITEMS = SPREAD.pages * SPREAD.rows;
const TERMS = ['architecture', 'editorial', 'typography'];
const FRAME_TEXT = Array.makeBy(10, () => [...TERMS, 'baseline', 'grid', 'layout', 'معماری', 'طراحی', 'صفحه‌آرایی', 'حروفچینی']).flat();
const PATHS = { columns: 80, rows: 50 } as const;
const FORM_TITLE = 'Benchmark form';

// --- [MODELS] --------------------------------------------------------------------------

const Done = Schema.Literal(true);

// --- [COMPOSITION] ---------------------------------------------------------------------

const suites = {
    photoshop: Effect.fnUntraced(function* (context: Parameters<typeof openAtelierSession>[1]) {
        const { run, timeScript, timeView, measure } = yield* openAtelierSession(UxpManifest.hosts.PS.product, context);
        const id = yield* Effect.acquireRelease(
            run(
                `const { app, action, imaging, constants } = require("photoshop");
const doc = await app.createDocument({ width: 2048, height: 1024, resolution: 72, mode: constants.NewDocumentMode.RGB, fill: constants.DocumentFill.TRANSPARENT, profile: "sRGB IEC61966-2.1" });
const pixels = Uint8Array.from({ length: doc.width * doc.height * 4 }, (_, index) => (index % 4 === 3 ? 255 : (index * 17) % 256));
const image = await imaging.createImageDataFromBuffer(pixels, { width: doc.width, height: doc.height, components: 4, chunky: true, colorSpace: "RGB", colorProfile: "sRGB IEC61966-2.1" });
await imaging.putPixels({ documentID: doc.id, layerID: doc.layers[0].id, imageData: image });
await image.dispose();
await action.batchPlay(Array.from({ length: ${LAYERS - 1} }, () => ({ _obj: "make", _target: [{ _ref: "layer" }] })), {});
return doc.id;`,
                Schema.Int,
            ),
            (opened) => run(`const { app } = require("photoshop");\nawait app.documents.find((item) => item.id === ${opened}).closeWithoutSaving();\nreturn true;`, Done).pipe(Effect.orDie),
        );
        const layers = `const { app, action, constants } = require("photoshop");
const layers = [...app.documents.find((item) => item.id === ${id}).layers];
const set = (layer, opacity, mode) => ({ _obj: "set", _target: [{ _ref: "layer", _id: layer.id }], to: { _obj: "layer", opacity: { _unit: "percentUnit", _value: opacity }, mode: { _enum: "blendMode", _value: mode } } });
const changes = layers.map((layer, index) => set(layer, 25 + (index % 70), index % 2 === 0 ? "normal" : "multiply"));`;
        return yield* measure([
            ...[
                { name: 'one batchPlay call', work: 'await action.batchPlay(changes, {});' },
            ].map(({ name, work }) => ({
                name: `change opacity and blend mode of ${LAYERS} layers, ${name}`,
                timed: timeScript(`${layers}
const start = Date.now();
${work}
return { hostMs: Date.now() - start, digest: layers.map((layer) => Math.round(layer.opacity) + (layer.blendMode === constants.BlendMode.MULTIPLY ? " multiply" : " normal")).join() };`),
                expected: Array.makeBy(LAYERS, (index) => `${25 + (index % 70)} ${index % 2 === 0 ? 'normal' : 'multiply'}`).join(),
                restore: run(`${layers}\nawait action.batchPlay(layers.map((layer) => set(layer, 100, "normal")), {});\nreturn true;`, Done),
            })),
            { name: 'view 2048 x 1024 px document', timed: timeView(`/document[@id=${id}]`), expected: '1 image, 2 wide' },
        ]);
    }, Effect.scoped),

    indesign: Effect.fnUntraced(function* (context: Parameters<typeof openAtelierSession>[1]) {
        const { run, timeScript, measure } = yield* openAtelierSession(UxpManifest.hosts.ID.product, context);
        const id = yield* Effect.acquireRelease(
            run(
                `const { app } = require("indesign");
const doc = app.documents.add(false);
doc.documentPreferences.pagesPerDocument = ${SPREAD.pages};
const contents = ${Formatter.formatJson(FRAME_TEXT.join(' '))};
doc.pages.everyItem().getElements().forEach((page) => {
  for (let row = 0; row < ${SPREAD.rows}; row++) page.textFrames.add({ geometricBounds: [36 + row * 68, 36, 94 + row * 68, 276], contents });
});
return doc.id;`,
                Schema.Int,
            ),
            (opened) =>
                run(
                    `const { app, NothingEnum, SaveOptions } = require("indesign");
app.findGrepPreferences = NothingEnum.NOTHING;
app.changeGrepPreferences = NothingEnum.NOTHING;
app.documents.itemByID(${opened}).close(SaveOptions.NO);
return true;`,
                    Done,
                ).pipe(Effect.orDie),
        );
        return yield* measure(
            [
                ...[
                    { name: 'everyItem', work: 'doc.textFrames.everyItem().nonprinting = true;' },
                ].map(({ name, work }) => ({ name: `set nonprinting on ${SPREAD_ITEMS} text frames, ${name}`, work, undo: 'FAST_ENTIRE_SCRIPT', digest: 'doc.textFrames.everyItem().nonprinting.filter(Boolean).length', expected: String(SPREAD_ITEMS) })),
            ].map(({ name, work, undo, digest, expected }) => ({
                name,
                timed: timeScript(`const { app, NothingEnum, ScriptLanguage, UndoModes } = require("indesign");
const doc = app.documents.itemByID(${id});
const steps = doc.undoHistory.length;
try {
  const start = Date.now();
  app.doScript(() => {
${work}
  }, ScriptLanguage.UXPSCRIPT, [], UndoModes.${undo}, "Benchmark");
  return { hostMs: Date.now() - start, digest: String(${digest}) };
} finally {
  if (doc.undoHistory.length > steps) doc.undo();
}`),
                expected,
            })),
        );
    }, Effect.scoped),

    illustrator: Effect.fnUntraced(function* (context: Parameters<typeof openAtelierSession>[1]) {
        const { run, timeScript, measure } = yield* openAtelierSession(UxpManifest.hosts.AI.product, context);
        const document = yield* Effect.acquireRelease(
            run(
                `var doc = app.documents.add(DocumentColorSpace.RGB, ${PATHS.columns * 24}, ${PATHS.rows * 24});
for (var row = 0; row < ${PATHS.rows}; row++) {
  for (var column = 0; column < ${PATHS.columns}; column++) doc.pathItems.rectangle(20 + row * 24, 4 + column * 24, 16, 16);
}
return doc.name;`,
                Schema.NonEmptyString,
            ).pipe(Effect.map((name) => `app.documents.getByName(${Formatter.formatJson(name)})`)),
            (opened) => run(`${opened}.close(SaveOptions.DONOTSAVECHANGES);\nreturn true;`, Done).pipe(Effect.orDie),
        );
        const count = PATHS.columns * PATHS.rows;
        return yield* measure(
            [
                { name: 'menu command', work: 'app.executeMenuCommand("selectall");' },
            ].map(({ name, work }) => ({
                name: `select ${count} paths, ${name}`,
                timed: timeScript(`var doc = ${document};
doc.activate();
doc.selection = null;
$.hiresTimer;
${work}
var elapsed = $.hiresTimer;
return { hostMs: elapsed / 1000, digest: String(doc.selection.length) };`),
                expected: String(count),
            })),
        );
    }, Effect.scoped),

    acrobat: Effect.fnUntraced(function* (context: Parameters<typeof openAtelierSession>[1]) {
        const { run, timeScript, measure } = yield* openAtelierSession('com.adobe.Acrobat.Pro', context);
        const form = `var doc = app.activeDocs.filter(function (item) { return item.info.Title === ${Formatter.formatJson(FORM_TITLE)}; })[0];`;
        yield* Effect.acquireRelease(
            run(
                `var doc = app.newDoc();
doc.info.Title = ${Formatter.formatJson(FORM_TITLE)};
doc.disclosed = true;
for (var added = 1; added < ${SPREAD.pages}; added++) doc.newPage();
for (var index = 0; index < ${SPREAD_ITEMS}; index++) {
  var top = 740 - (index % ${SPREAD.rows}) * 64;
  var field = doc.addField("Field" + (1000 + index), "text", Math.floor(index / ${SPREAD.rows}), [72, top, 360, top - 24]);
  field.defaultValue = "value " + (1000 + index);
  field.value = field.defaultValue;
}
return true;`,
                Done,
            ),
            () => run(`${form}\ndoc.closeDoc(true);\nreturn true;`, Done).pipe(Effect.orDie),
        );
        return yield* measure([
            {
                name: `read ${SPREAD_ITEMS} field values`,
                timed: timeScript(`${form}
var values = [];
var start = Date.now();
for (var index = 0; index < ${SPREAD_ITEMS}; index++) values.push(doc.getField("Field" + (1000 + index)).valueAsString);
return { hostMs: Date.now() - start, digest: values.join() };`),
                expected: Array.makeBy(SPREAD_ITEMS, (index) => `value ${1000 + index}`).join(),
            },
        ]);
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
