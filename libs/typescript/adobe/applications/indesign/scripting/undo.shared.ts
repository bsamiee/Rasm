import { HostError } from '@rasm/object-model/host-error';
import type indesign from 'adobe:indesign';
import { Array, Deferred, Effect } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Host = Pick<typeof indesign, 'app' | 'ScriptLanguage' | 'UndoModes' | 'UserInteractionLevels'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runInUndoStep = <A>({ app, ScriptLanguage, UndoModes, UserInteractionLevels }: Host, body: () => A, label: string): A => {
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
const undoStep = Effect.fnUntraced(function* <A, E, R>(host: Host & Pick<typeof indesign, 'SaveOptions'>, label: string, body: Effect.Effect<A, E, R>) {
    const { app, SaveOptions } = host;
    const [opened, outcome, sync] = [app.documents.everyItem().id, yield* Deferred.make<A, E | HostError>(), Effect.runSyncWith(yield* Effect.context<R>())];
    const close = (id: number) => Effect.sync(() => app.documents.itemByID(id).close(SaveOptions.NO));
    yield* Effect.try({ try: () => runInUndoStep(host, () => sync(body.pipe(Deferred.into(outcome), Effect.andThen(Deferred.await(outcome)))), label), catch: HostError.refused(label) }).pipe(Effect.catch((error) => Deferred.fail(outcome, error)));
    return yield* Deferred.await(outcome).pipe(Effect.onError(() => Effect.forEach(Array.difference(app.documents.everyItem().id, opened), close, { discard: true })));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runInUndoStep, undoStep };
