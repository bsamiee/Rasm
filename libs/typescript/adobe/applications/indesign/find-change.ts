import { ObjectModelError } from '@rasm/object-model/errors';
import { preserve } from '@rasm/object-model/preserve';
import { SearchError } from '@rasm/search/errors';
import type { Application, Document, InDesignDOMObject, PageItem, Text } from 'adobe:indesign';
import { Array, Effect, Formatter, identity, Match, Number, Option, Predicate, Struct } from 'effect';
import { InDesign } from '#/application';
import { InDesignObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

type Mode<Key = keyof Application> = Key extends `findChange${infer Name}Options` ? (`find${Name}Preferences` extends keyof Application ? Name : never) : never;
type Preferences<Name extends string> = Name extends keyof Application ? Partial<Application[Name]> : never;

// --- [OPERATIONS] ----------------------------------------------------------------------

const countItems = Match.type<number | readonly unknown[]>().pipe(Match.when(Predicate.isNumber, identity<number>), Match.orElse(Array.length));
const formatContents = Match.type<unknown>().pipe(
    Match.when(InDesign.is.Enumerator, (special) => `<${special.toString()}>`),
    Match.when(Predicate.isString, identity<string>),
    Match.orElse(Formatter.format),
);
const describeMatch = (match: Text | PageItem) => {
    const text = Option.liftPredicate(match, InDesign.is.Text);
    const container = Option.match(text, { onNone: () => Option.liftPredicate(match, InDesign.is.PageItem), onSome: ({ parentTextFrames }) => Option.filter(Array.head(parentTextFrames), InDesign.is.PageItem) });
    return { specifier: match.toSpecifier(), text: Option.map(text, ({ contents }) => Array.ensure<unknown>(contents).map(formatContents).join('')), page: container.pipe(Option.flatMapNullishOr(Struct.get('parentPage')), Option.map(Struct.get('name'))) };
};
const applyPreferences = Effect.fnUntraced(function* (member: `${'find' | 'change'}${Mode}Preferences` | `findChange${Mode}Options`, values: object = {}) {
    const { app, NothingEnum } = yield* InDesign;
    const reset = Effect.try({ try: () => Object.assign(app, { [member]: NothingEnum.NOTHING })[member], catch: ObjectModelError.refused(`reset of ${member}`) });
    yield* Effect.acquireRelease(new InDesignObject({ object: app[member] }).snapshot().pipe(Effect.tap(reset)), (saved) =>
        reset.pipe(
            Effect.orDie,
            Effect.flatMap((cleared) => preserve(cleared, {}, saved).pipe(Effect.scoped, Effect.orDie)),
        ),
    );
    yield* new InDesignObject({ object: app[member] }).write({ ...values });
});
const search = Effect.fnUntraced(function* (mode: Mode, { find, change, options, targets }: { readonly find?: object | undefined; readonly change?: object | undefined; readonly options?: object | undefined; readonly targets?: readonly InDesignDOMObject<unknown>[] | undefined }) {
    const methods = { find: `find${mode}`, change: `change${mode}` } as const;
    const { app } = yield* InDesign;
    yield* Effect.all([applyPreferences(`${methods.find}Preferences`, find), applyPreferences(`findChange${mode}Options`, options), applyPreferences(`${methods.change}Preferences`, change)]);
    const searched = yield* Effect.forEach(targets ?? [yield* InDesign.currentDocument], (each) =>
        Effect.fromOption(
            Option.liftPredicate(each, (scope): scope is InDesignDOMObject<unknown> & Pick<Document, `${'find' | 'change'}${Mode}`> => InDesign.hasMember(methods.change)(scope)),
            () => SearchError.from({ _tag: 'Missing' }, `${mode} search target`, { query: each.toSpecifier() })(),
        ),
    );
    const results = yield* Effect.forEach(
        searched,
        Effect.fnUntraced(function* (scope) {
            yield* new InDesignObject({ object: scope }).document.pipe(
                Option.filter(({ windows }) => windows.length > 0),
                Option.map((document) => preserve(app, { activeDocument: document })),
                Effect.transposeOption,
            );
            const refused = ObjectModelError.refused(`${mode} search of ${scope.toSpecifier()}`);
            const [found, matches] = yield* Effect.try({
                try: () => {
                    const hits = scope[methods.find]();
                    return [countItems(hits), Predicate.isNumber(hits) ? [] : hits.map(describeMatch)] as const;
                },
                catch: refused,
            });
            const settings = app[`findChange${mode}Options`];
            const count = Effect.try({ try: () => countItems(scope[methods.find]()), catch: refused });
            const changeable = settings.includeLockedLayersForFind || settings.includeLockedStoriesForFind ? Effect.andThen(preserve(settings, { includeLockedLayersForFind: false, includeLockedStoriesForFind: false }), count) : Effect.succeed(found);
            const applyChange = Effect.tap(changeable, Effect.try({ try: () => scope[methods.change](), catch: refused }));
            return { found, matches, changed: change === undefined ? 0 : yield* applyChange };
        }, Effect.scoped),
    );
    return { found: Number.sumAll(Array.map(results, Struct.get('found'))), changed: change === undefined ? Option.none() : Option.some(Number.sumAll(Array.map(results, Struct.get('changed')))), matches: Array.flatMap(results, Struct.get('matches')) };
}, Effect.scoped);
const findChange = <const M extends Mode>(
    mode: M,
    query: { readonly find?: Preferences<`find${M}Preferences`> | undefined; readonly change?: Preferences<`change${M}Preferences`> | undefined; readonly options?: Preferences<`findChange${M}Options`> | undefined; readonly targets?: readonly InDesignDOMObject<unknown>[] | undefined },
) => (query.change === undefined ? search(mode, query) : InDesign.commit(`Change ${mode}`, search(mode, query)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { findChange };
