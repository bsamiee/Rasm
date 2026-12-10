import { Effect, Formatter } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';
import { FixtureCache } from '#/adobe/fixture-cache';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED = 42;
const ILLUSTRATOR_SPECS = {
    cad500: { layers: 12, paths: 500, artboardWidth: 1600, artboardHeight: 1200, seed: SEED },
    cad4000: { layers: 12, paths: 4000, artboardWidth: 2400, artboardHeight: 1800, seed: SEED },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const IllustratorFixture = {
    build: Effect.fn('IllustratorFixture.build')(function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, kind: keyof typeof ILLUSTRATOR_SPECS) {
        const spec = ILLUSTRATOR_SPECS[kind];
        const outPath = yield* FixtureCache.build(kind, {
            extension: 'ai',
            spec: { ...spec, generator: 2 },
            build: (target) =>
                session.execute(
                    `var prior = app.userInteractionLevel;
app.userInteractionLevel = UserInteractionLevel.DONTDISPLAYALERTS;
try {
var doc = app.documents.add(DocumentColorSpace.RGB, ${spec.artboardWidth}, ${spec.artboardHeight});
try {
for (var l = 1; l < ${spec.layers}; l++) { var layer = doc.layers.add(); layer.name = "CAD_Layer_" + l; }
var s = ${spec.seed};
for (var i = 0; i < ${spec.paths}; i++) {
  s = (s * 1664525 + 1013904223) % 4294967296;
  var target = doc.layers[i % ${spec.layers}];
  var x = 20 + (s % ${spec.artboardWidth - 100});
  var y = 20 + ((s >> 8) % ${spec.artboardHeight - 100});
  var p = target.pathItems.rectangle(y + 30, x, 24 + (i % 40), 18 + (i % 30));
  p.stroked = true; p.filled = (i % 2 === 0);
}
doc.saveAs(new File(${Formatter.formatJson(target.path)}), new IllustratorSaveOptions());
var count = doc.pathItems.length;
return { count: count };
} finally { doc.close(SaveOptions.DONOTSAVECHANGES); }
} finally { app.userInteractionLevel = prior; }`,
                ),
        });
        return { path: outPath, ...spec };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorFixture };
