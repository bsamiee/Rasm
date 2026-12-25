import type indesign from 'adobe:indesign';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInUndoStep = <A>({ app, ScriptLanguage, UndoModes }: Pick<typeof indesign, 'app' | 'ScriptLanguage' | 'UndoModes'>, body: () => A, label: string): A => {
    const completion: { read?: () => A } = {};
    const refused = (error: unknown) => () => {
        throw error;
    };
    try {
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
    }
    return (completion.read ?? refused(new Error('doScript returned before its function ran')))();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInUndoStep };
