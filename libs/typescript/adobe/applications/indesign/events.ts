import { ObjectModelError } from '@rasm/object-model/errors';
import { UxpPlugin } from '@rasm/uxp/plugin';
import type { EventTargetDOMObject, InDesignEventMap } from 'adobe:indesign';
import { Array, Effect, HashSet, Result, Stream } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const events = (select: (host: InDesign['Service']) => readonly [EventTargetDOMObject<unknown>, readonly (keyof InDesignEventMap)[]]) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const [host, { id }] = yield* Effect.all([InDesign, UxpPlugin]);
            const [target, types] = select(host);
            const subscription = yield* host.subscribe;
            const keys = HashSet.fromIterable(yield* Effect.try({ try: () => Array.map(types, (type) => host.listen(target, type, id)), catch: ObjectModelError.refused(`listeners of ${types.join(', ')}`) }));
            return Stream.fromSubscription(subscription).pipe(Stream.filterMap(([key, event]) => (HashSet.has(keys, key) ? Result.succeed(event) : Result.failVoid)));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { events };
