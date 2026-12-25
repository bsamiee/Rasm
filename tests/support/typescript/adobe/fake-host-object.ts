import { Function, Option, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fakeHostObject = <T extends object>(stated: Partial<T>): T =>
    new Proxy(Function.cast<Partial<T>, T>(stated), {
        get: (target, name): unknown =>
            Option.liftPredicate(name, (each) => each === 'then' || Predicate.isSymbol(each) || each in target).pipe(
                Option.map((each): unknown => Reflect.get(target, each)),
                Option.getOrThrowWith(() => new Error(`${String(name)} is not stated on this host value`)),
            ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeHostObject };
