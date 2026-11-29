import { Unmatched } from '@rasm/search/unmatched';
import { HostError } from '@rasm/object-model/host-object';
import { Reference, Selector, Specifier } from '@rasm/object-model/specifier';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, Effect, Equal, flow, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign, type Owned, owning } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readIdKind = (path: string) =>
    Schema.decodeOption(Specifier.FromString)(path).pipe(
        Option.filter(({ end, selector }) => end === undefined && Option.exists(selector, (step) => Selector.guards.Key(step) && step.key === 'id')),
        Option.flatMap(({ steps }) => Array.last(steps)),
        Option.map(Struct.get('kind')),
    );
const resolve = Effect.fn('resolve')(function* (specifier: Specifier) {
    const [host, text, query] = [yield* InDesign, specifier.path, Option.some(specifier.path)];
    const resolvePath = (path: string): Option.Option<InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[]> => {
        const requested = readIdKind(path);
        const valid = (each: unknown): each is InDesignDOMObject<unknown> => host.domObject(each) && each.isValid && (Option.isNone(requested) || Equal.equals(readIdKind(each.toSpecifier()), requested));
        return Option.filter(Option.liftThrowable((): unknown => host.app.doScript('resolve(arguments[0])', host.ScriptLanguage.JAVASCRIPT, [path]))(), (resolved): resolved is InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] => (Array.isArray(resolved) ? resolved.every(valid) : valid(resolved)));
    };
    const listResolved = flow(resolvePath, Option.toArray, Array.flatMap(Array.ensure));
    const missed = (): Effect.Effect<readonly InDesignDOMObject<unknown>[], Unmatched> => {
        const container = Array.head(listResolved(specifier.parent));
        const fields = Option.match(container, { onNone: Array.empty, onSome: (at) => Record.toEntries(host.declaration(at.constructorName).fields) });
        const read = (field: string): unknown => Option.getOrUndefined(Option.map(container, (at): unknown => Reflect.get(at, field)));
        return Option.match(specifier.selector, {
            onNone: () => {
                const held = Array.filterMap(fields, ([field, { collection }]) => (Option.isSome(collection) ? Result.succeed(read(field)) : Result.failVoid)).filter(host.collection);
                const collections = Array.flatMapNullishOr(held, (items) => items.everyItem());
                return Array.findFirst(collections, (every) => (every.toSpecifier() === text ? Option.some(every.getElements()) : Option.none())).pipe(Effect.fromOption(() => Unmatched.of({ subject: 'object', query, candidates: specifier.isProperty ? [] : Array.map(collections, (every) => every.toSpecifier()) })));
            },
            onSome: (selector) => {
                const siblings = listResolved(specifier.withoutSelector);
                const sibling = Option.map(Array.head(siblings), (each) => each.constructorName);
                return Selector.match(selector, {
                    Index: () => Unmatched.of({ subject: Array.isReadonlyArrayNonEmpty(siblings) ? `object among indexes 0 to ${siblings.length - 1}` : 'object', query }),
                    Key: () => {
                        const related = fields.flatMap(([field, { array }]) => (Option.isSome(sibling) && Equal.equals(array, sibling) ? Array.ensure<unknown>(read(field)) : [])).filter(host.named);
                        return Unmatched.of({ subject: 'object', query, candidates: Array.dedupe(Array.map([...siblings, ...related.filter((each) => Option.contains(specifier.name, each.name))], (each) => each.toSpecifier())) });
                    },
                });
            },
        });
    };
    return yield* Option.match(resolvePath(text), {
        onSome: (resolved) => Effect.succeed(specifier.root || Option.isSome(specifier.selector) || specifier.isProperty ? resolved : Array.ensure(resolved)),
        onNone: () => (specifier.end === undefined ? missed() : Unmatched.of({ subject: 'range', query })),
    });
});
const locate = Effect.fnUntraced(function* (specifier: Specifier) {
    const [host, found] = yield* Effect.all([InDesign, resolve(specifier)]);
    return host.domObject(found) ? found : yield* Unmatched.of({ subject: 'object', query: Option.some(specifier.path) });
});
const referenceUnsafe = (object: InDesignDOMObject<unknown>): Reference => {
    const valid = object.isValid;
    const name: unknown = valid && owning('name')(object) ? object.name : undefined;
    return Reference.make({ type: object.constructorName, specifier: object.toSpecifier(), name: Option.liftPredicate(name, Predicate.isString), valid });
};
const reference = (object: InDesignDOMObject<unknown>): Effect.Effect<Reference, HostError> => Effect.try({ try: () => referenceUnsafe(object), catch: HostError.refused('object reference') });
const collect = (items: Owned['everyItem']) => ({ type: items.constructorName, length: items.length, specifier: Option.map(Option.fromNullishOr(items.everyItem()), (every) => every.toSpecifier()) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { collect, locate, reference, referenceUnsafe, resolve };
