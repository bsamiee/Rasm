import { Function, Option, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fakeHostObject = <T extends object>(members: Partial<T>): T => {
    const member = (target: object, name: string | symbol) => Option.liftPredicate(name, (each) => each === 'then' || Predicate.isSymbol(each) || each in target).pipe(Option.getOrThrowWith(() => new Error(`${String(name)} is not members on this host value`)));
    return new Proxy(Function.cast<Partial<T>, T>(members), { get: (target, name): unknown => Reflect.get(target, member(target, name)), has: (target, name) => Reflect.has(target, member(target, name)) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeHostObject };
