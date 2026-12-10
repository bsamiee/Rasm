import { Effect, Formatter } from 'effect';
import type { AtelierSession } from '#/adobe/atelier-session';
import { OpenedDocument } from '#/adobe/opened-document';

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignLease = {
    open: Effect.fn('InDesignLease.open')(
        function* (session: Effect.Success<ReturnType<typeof AtelierSession.open>>, filePath: string) {
            const opened = yield* session
                .execute(
                    `const { app, UserInteractionLevels } = require("indesign");
const prior = app.scriptPreferences.userInteractionLevel;
app.scriptPreferences.userInteractionLevel = UserInteractionLevels.NEVER_INTERACT;
try {
  const doc = app.open(${Formatter.formatJson(filePath)}, false);
  return { id: doc.id, count: doc.textFrames.length };
} finally {
  app.scriptPreferences.userInteractionLevel = prior;
}`,
                )
                .pipe(Effect.flatMap(OpenedDocument.decode(`InDesign failed to open ${filePath}`)));
            return {
                id: opened.id,
                initialFrames: opened.count,
                runRolledBack: (body: string, options?: { readonly redraw?: boolean; readonly fastUndo?: boolean }) => {
                    const redraw = options?.redraw ?? false;
                    const undoMode = (options?.fastUndo ?? true) ? 'UndoModes.FAST_ENTIRE_SCRIPT' : 'UndoModes.ENTIRE_SCRIPT';
                    return session.executeTimed({
                        body: `const { app, ScriptLanguage, UndoModes, UserInteractionLevels } = require("indesign");
const priorRedraw = app.scriptPreferences.enableRedraw;
const priorLevel = app.scriptPreferences.userInteractionLevel;
app.scriptPreferences.enableRedraw = ${redraw};
app.scriptPreferences.userInteractionLevel = UserInteractionLevels.NEVER_INTERACT;
const doc = app.documents.itemByID(${opened.id});
const beforeUndo = doc.undoHistory.length;
let out = { digest: "", value: null, metrics: {} };
try {
  app.doScript(() => { out = (() => {
${body}
  })(); }, ScriptLanguage.UXPSCRIPT, [], ${undoMode}, "Bench Step");
  return out;
} finally {
  try { if (doc.undoHistory.length > beforeUndo) doc.undo(); } finally {
    app.scriptPreferences.enableRedraw = priorRedraw;
    app.scriptPreferences.userInteractionLevel = priorLevel;
  }
}`,
                    });
                },
                close: () =>
                    session.execute(
                        `const { app, SaveOptions, UserInteractionLevels } = require("indesign");
const prior = app.scriptPreferences.userInteractionLevel;
app.scriptPreferences.userInteractionLevel = UserInteractionLevels.NEVER_INTERACT;
try {
  const doc = app.documents.itemByID(${opened.id});
  if (doc.isValid) doc.close(SaveOptions.NO);
  return true;
} finally {
  app.scriptPreferences.userInteractionLevel = prior;
}`,
                    ),
            } as const;
        },
        (acquire) => Effect.acquireRelease(acquire, (lease) => lease.close().pipe(Effect.orDie)),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignLease };
