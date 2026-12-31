import { ObjectModelError } from '@rasm/object-model/errors';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { SearchError } from '@rasm/search/errors';
import type { Application, Document, InDesignDOMObject, PageItem, Text } from 'adobe:indesign';
import { Array, Chunk, Effect, Formatter, identity, Match, Option, Predicate, Struct } from 'effect';
import { InDesign } from '#/application';
import { InDesignObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

type Mode<Key = keyof Application> = Key extends `findChange${infer Name}Options` ? (`find${Name}Preferences` extends keyof Application ? Name : never) : never;
type Preferences<Name extends string> = Name extends keyof Application ? Partial<Application[Name]> : never;

interface Search<M extends Mode> {
    readonly find?: Preferences<`find${M}Preferences`> | undefined;
    readonly change?: Preferences<`change${M}Preferences`> | undefined;
    readonly options?: Preferences<`findChange${M}Options`> | undefined;
    readonly targets?: readonly InDesignDOMObject<unknown>[] | undefined;
    readonly offset?: number | undefined;
    readonly limit?: number | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findChange = <const M extends Mode>(mode: M, query: Search<NoInfer<M>>) => {
    const work = search(mode, query);
    return query.change === undefined ? work : InDesign.commit(`Change ${mode}`, work);
};

const search = Effect.fnUntraced(function* (mode: Mode, { find, change, options, targets, offset = 0, limit = Number.POSITIVE_INFINITY }: Search<Mode>) {
    const methods = { find: `find${mode}`, change: `change${mode}` } as const;
    const { app } = yield* InDesign;
    yield* Effect.all([applyPreferences(`${methods.find}Preferences`, find), applyPreferences(`findChange${mode}Options`, options), applyPreferences(`${methods.change}Preferences`, change)]);
    const scopes = yield* Effect.forEach(targets ?? [yield* InDesign.currentDocument], (each) =>
        Effect.fromOption(
            Option.liftPredicate(each, (scope): scope is InDesignDOMObject<unknown> & Pick<Document, `${'find' | 'change'}${Mode}`> => InDesign.hasMember(methods.change)(scope)),
            () => SearchError.from({ _tag: 'Missing' }, `${mode} search target`, { query: each.toSpecifier() })(),
        ),
    );
    const matches = yield* Effect.reduce(
        scopes,
        () => ({ matchCount: 0, listed: 0, pages: Chunk.empty<readonly ReturnType<typeof describeMatch>[]>() }),
        ({ matchCount, listed, pages }, scope) =>
            Effect.gen(function* () {
                yield* new InDesignObject({ object: scope }).document.pipe(
                    Option.filter(({ windows }) => windows.length > 0),
                    Option.map((document) => preserveProperties(app, { activeDocument: document })),
                    Effect.transposeOption,
                );
                const refusal = ObjectModelError.refused(`${mode} search of ${scope.toSpecifier()}`);
                const result = yield* Effect.try({
                    try: () => {
                        const hits = scope[methods.find]();
                        return Predicate.isNumber(hits) ? { matchCount: matchCount + hits, listed, pages } : { matchCount: matchCount + hits.length, listed: listed + hits.length, pages: Chunk.append(pages, hits.slice(Math.max(0, offset - listed), Math.max(0, offset + limit - listed)).map(describeMatch)) };
                    },
                    catch: refusal,
                });
                yield* change === undefined ? Effect.void : Effect.try({ try: () => scope[methods.change](), catch: refusal });
                return result;
            }).pipe(Effect.scoped),
    );
    return { matchCount: matches.matchCount, changeCount: Option.as(Option.fromUndefinedOr(change), matches.matchCount), matches: Array.flatten(Chunk.toReadonlyArray(matches.pages)) };
}, Effect.scoped);

const applyPreferences = Effect.fnUntraced(function* (member: `${'find' | 'change'}${Mode}Preferences` | `findChange${Mode}Options`, values: object = {}) {
    const { app, NothingEnum } = yield* InDesign;
    const reset = Effect.try({ try: () => Object.assign(app, { [member]: NothingEnum.NOTHING })[member], catch: ObjectModelError.refused(`reset of ${member}`) });
    yield* Effect.acquireRelease(new InDesignObject({ object: app[member] }).snapshot().pipe(Effect.tap(reset)), (saved) =>
        reset.pipe(
            Effect.orDie,
            Effect.flatMap((cleared) => preserveProperties(cleared, {}, saved).pipe(Effect.scoped, Effect.orDie)),
        ),
    );
    yield* new InDesignObject({ object: app[member] }).write({ ...values });
});

const describeMatch = (match: Text | PageItem) => {
    const text = Option.liftPredicate(match, InDesign.is.Text);
    const container = Option.match(text, { onNone: () => Option.liftPredicate(match, InDesign.is.PageItem), onSome: ({ parentTextFrames }) => Option.filter(Array.head(parentTextFrames), InDesign.is.PageItem) });
    return { specifier: match.toSpecifier(), text: Option.map(text, ({ contents }) => Array.ensure<unknown>(contents).map(formatContents).join('')), page: container.pipe(Option.flatMapNullishOr(Struct.get('parentPage')), Option.map(Struct.get('name'))) };
};

const formatContents = Match.type<unknown>().pipe(
    Match.when(InDesign.is.Enumerator, (special) => `<${special.toString()}>`),
    Match.when(Predicate.isString, identity<string>),
    Match.orElse(Formatter.format),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { findChange };
