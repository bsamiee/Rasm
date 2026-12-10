import { Effect, Formatter } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';
import { FixtureCache } from '#/adobe/fixture-cache';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED = 42;
const INDESIGN_SPECS = {
    editorial10p: { pages: 10, framesPerPage: 10, tables: 8, wordsPerFrame: 60, seed: SEED },
    editorial50p: { pages: 50, framesPerPage: 10, tables: 40, wordsPerFrame: 100, seed: SEED },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignFixture = {
    build: Effect.fn('InDesignFixture.build')(function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, kind: keyof typeof INDESIGN_SPECS) {
        const spec = INDESIGN_SPECS[kind];
        const outPath = yield* FixtureCache.build(kind, {
            extension: 'indd',
            spec: { ...spec, generator: 2 },
            build: (target) =>
                session.execute(
                    `const { app, SaveOptions, ScriptLanguage, UndoModes, UserInteractionLevels } = require("indesign");
const priorRedraw = app.scriptPreferences.enableRedraw;
const priorLevel = app.scriptPreferences.userInteractionLevel;
app.scriptPreferences.enableRedraw = false;
app.scriptPreferences.userInteractionLevel = UserInteractionLevels.NEVER_INTERACT;
try {
  const doc = app.documents.add(false);
  try {
  app.doScript(() => {
    const words = ["architecture", "editorial", "typography", "baseline", "grid", "layout", "معماری", "طراحی", "صفحه‌آرایی", "حروفچینی"];
    for (let s = 1; s <= 12; s++) { doc.paragraphStyles.add({ name: "BenchStyle_" + String(s).padStart(2, "0"), pointSize: 9 + (s % 5) }); }
    for (let p = 1; p < ${spec.pages}; p++) { doc.pages.add(); }
    let state = ${spec.seed};
    for (let p = 0; p < ${spec.pages}; p++) {
      const page = doc.pages.item(p);
      for (let f = 0; f < ${spec.framesPerPage}; f++) {
        const top = 36 + f * 68; const left = 36 + (f % 2) * 260;
        const frame = page.textFrames.add({ geometricBounds: [top, left, top + 58, left + 240] });
        const tokens = [];
        for (let w = 0; w < ${spec.wordsPerFrame}; w++) { state = (Math.imul(state, 1664525) + 1013904223) >>> 0; tokens.push(words[state % words.length]); }
        frame.contents = tokens.join(" ");
        frame.parentStory.paragraphs.everyItem().appliedParagraphStyle = doc.paragraphStyles.itemByName("BenchStyle_" + String((p + f) % 12 + 1).padStart(2, "0"));
      }
    }
    for (let t = 0; t < ${spec.tables}; t++) { const hostFrame = doc.textFrames.item(t % doc.textFrames.length); hostFrame.insertionPoints.lastItem().tables.add({ bodyRowCount: 3, columnCount: 3 }); }
  }, ScriptLanguage.UXPSCRIPT, [], UndoModes.FAST_ENTIRE_SCRIPT, "Build Editorial Fixture");
  doc.save(${Formatter.formatJson(target.path)});
  const frames = doc.textFrames.length;
  return { frames };
  } finally { doc.close(SaveOptions.NO); }
} finally {
  app.scriptPreferences.enableRedraw = priorRedraw;
  app.scriptPreferences.userInteractionLevel = priorLevel;
}`,
                ),
        });
        return { path: outPath, ...spec };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignFixture };
