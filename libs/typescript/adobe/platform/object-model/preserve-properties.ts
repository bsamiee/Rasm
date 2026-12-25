import { Effect, flow, Record, Struct } from 'effect';
import { ObjectModelError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const preserveProperties = <T extends object>(target: T, replacements: Partial<T>, saved?: Record.ReadonlyRecord<string, unknown>) => {
    const access = <A>(key: string, run: () => A) => Effect.try({ try: run, catch: ObjectModelError.refused(`property ${key}`) });
    const write = ([key, value]: readonly [string, unknown]) => access(key, () => Object.assign(target, { [key]: value }));
    const keys = Struct.keys(replacements);
    const read = Effect.map(
        Effect.forEach(keys, (key) => access(key, (): readonly [string, unknown] => [key, Reflect.get(target, key)])),
        Record.fromEntries,
    );
    return Effect.acquireRelease(saved === undefined ? read : Effect.succeed(saved), flow(Record.toEntries, Effect.validate(write, { discard: true }), Effect.orDie)).pipe(Effect.tap(Effect.forEach(keys, (key) => write([key, replacements[key]]), { discard: true })));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { preserveProperties };
