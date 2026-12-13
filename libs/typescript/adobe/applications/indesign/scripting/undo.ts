import type indesign from 'adobe:indesign';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInUndoStep = <A>({ app, ScriptLanguage, UndoModes, UserInteractionLevels }: Pick<typeof indesign, 'app' | 'ScriptLanguage' | 'UndoModes' | 'UserInteractionLevels'>, body: () => A, label: string): A => {
    const { scriptPreferences } = app;
    const level = scriptPreferences.userInteractionLevel;
    const completion: { read?: () => A } = {};
    const refused = (error: unknown) => () => {
        throw error;
    };
    try {
        Object.assign(scriptPreferences, { userInteractionLevel: UserInteractionLevels.NEVER_INTERACT });
        app.doScript(
            () => {
                try {
                    const value = body();
                    completion.read ??= () => value;
                } catch (error) {
                    completion.read ??= refused(error);
                    throw error;
                }
            },
            ScriptLanguage.UXPSCRIPT,
            [],
            UndoModes.ENTIRE_SCRIPT,
            label,
        );
    } catch (error) {
        completion.read ??= refused(error);
    } finally {
        Object.assign(scriptPreferences, { userInteractionLevel: level });
    }
    return (completion.read ?? refused(new Error('doScript returned before its function ran')))();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInUndoStep };
