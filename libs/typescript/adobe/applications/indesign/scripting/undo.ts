import type indesign from 'adobe:indesign';
import { MutableRef, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInUndoStep = <A>({ app, ScriptLanguage, UndoModes, UserInteractionLevels }: Pick<typeof indesign, 'app' | 'ScriptLanguage' | 'UndoModes' | 'UserInteractionLevels'>, body: () => A, label: string): A => {
    const { scriptPreferences } = app;
    const level = scriptPreferences.userInteractionLevel;
    const outcome = MutableRef.make<Result.Result<A, unknown> | undefined>(undefined);
    Object.assign(scriptPreferences, { userInteractionLevel: UserInteractionLevels.NEVER_INTERACT });
    try {
        app.doScript(
            () => {
                try {
                    const value = body();
                    MutableRef.update(outcome, (first) => first ?? Result.succeed(value));
                } catch (error) {
                    MutableRef.update(outcome, (first) => first ?? Result.fail(error));
                    throw error;
                }
            },
            ScriptLanguage.UXPSCRIPT,
            [],
            UndoModes.ENTIRE_SCRIPT,
            label,
        );
    } catch (error) {
        MutableRef.update(outcome, (first) => first ?? Result.fail(error));
    } finally {
        Object.assign(scriptPreferences, { userInteractionLevel: level });
    }
    return Result.getOrThrowWith(MutableRef.get(outcome) ?? Result.fail(new Error('doScript returned before its function ran')), (error) => error);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInUndoStep };
