import { Effect, Record, Struct } from 'effect';
import { ObjectModelError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const preserve = <T extends object>(target: T, replacements: Partial<T>, saved?: Record.ReadonlyRecord<string, unknown>) => {
    const keys = Struct.keys(replacements);
    const refused = ObjectModelError.refused(`properties ${keys.join(', ')}`);
    return Effect.acquireRelease(Effect.try({ try: () => saved ?? Record.fromIterableWith(keys, (key): readonly [string, unknown] => [key, Reflect.get(target, key)]), catch: refused }), (held) =>
        Effect.validate(Record.toEntries(held), ([key, value]) => Effect.try({ try: () => Object.assign(target, { [key]: value }), catch: ObjectModelError.refused(`restore of ${key}`) }), { discard: true }).pipe(Effect.orDie),
    ).pipe(Effect.tap(Effect.try({ try: () => Object.assign(target, replacements), catch: refused })));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { preserve };
