import type indesign from 'adobe:indesign';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInUndoStep = <A>({ app, ScriptLanguage, UndoModes, UserInteractionLevels }: Pick<typeof indesign, 'app' | 'ScriptLanguage' | 'UndoModes' | 'UserInteractionLevels'>, body: () => A, label: string): A => {
    const { scriptPreferences } = app;
    const level = scriptPreferences.userInteractionLevel;
    const outcomes: ({ readonly ok: true; readonly value: A } | { readonly ok: false; readonly error: unknown })[] = [];
    Object.assign(scriptPreferences, { userInteractionLevel: UserInteractionLevels.NEVER_INTERACT });
    try {
        app.doScript(
            () => {
                try {
                    outcomes.push({ ok: true, value: body() });
                } catch (error) {
                    outcomes.push({ ok: false, error });
                    throw error;
                }
            },
            ScriptLanguage.UXPSCRIPT,
            [],
            UndoModes.ENTIRE_SCRIPT,
            label,
        );
    } catch (error) {
        outcomes.push({ ok: false, error });
    } finally {
        Object.assign(scriptPreferences, { userInteractionLevel: level });
    }
    const [outcome = { ok: false, error: new Error('doScript returned before its function ran') } as const] = outcomes;
    if (!outcome.ok) {
        throw outcome.error;
    }
    return outcome.value;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInUndoStep };
