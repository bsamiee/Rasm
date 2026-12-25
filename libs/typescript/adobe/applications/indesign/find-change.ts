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
const spellText = Match.type<unknown>().pipe(
    Match.when(InDesign.is.Enumerator, (special) => `<${special.toString()}>`),
    Match.when(Predicate.isString, identity<string>),
    Match.orElse(Formatter.format),
);
const describeMatch = (hit: Text | PageItem) => {
    const text = Option.liftPredicate(hit, InDesign.is.Text);
    const placed = Option.match(text, { onNone: () => Option.liftPredicate(hit, InDesign.is.PageItem), onSome: ({ parentTextFrames }) => Option.filter(Array.head(parentTextFrames), InDesign.is.PageItem) });
    return { specifier: hit.toSpecifier(), text: Option.map(text, ({ contents }) => Array.ensure<unknown>(contents).map(spellText).join('')), page: placed.pipe(Option.flatMapNullishOr(Struct.get('parentPage')), Option.map(Struct.get('name'))) };
};
const applyPreferences = Effect.fnUntraced(function* (member: `${'find' | 'change'}${Mode}Preferences` | `findChange${Mode}Options`, values: object = {}) {
    const { app, NothingEnum } = yield* InDesign;
    const reset = Effect.try({ try: () => Object.assign(app, { [member]: NothingEnum.NOTHING })[member], catch: ObjectModelError.refused(`reset of ${member}`) });
    yield* Effect.acquireRelease(new InDesignObject({ object: app[member] }).snapshot().pipe(Effect.tap(reset)), (held) =>
        reset.pipe(
            Effect.orDie,
            Effect.flatMap((cleared) => preserve(cleared, {}, held).pipe(Effect.scoped, Effect.orDie)),
        ),
    );
    yield* new InDesignObject({ object: app[member] }).write({ ...values });
});
const search = Effect.fnUntraced(function* (mode: Mode, { find, change, options, within }: { readonly find?: object | undefined; readonly change?: object | undefined; readonly options?: object | undefined; readonly within?: readonly InDesignDOMObject<unknown>[] | undefined }) {
    const members = { find: `find${mode}`, change: `change${mode}` } as const;
    const { app } = yield* InDesign;
    yield* Effect.all([applyPreferences(`${members.find}Preferences`, find), applyPreferences(`findChange${mode}Options`, options), applyPreferences(`${members.change}Preferences`, change)]);
    const scopes = yield* Effect.forEach(within ?? [yield* InDesign.currentDocument], (each) =>
        Effect.fromOption(
            Option.liftPredicate(each, (held): held is InDesignDOMObject<unknown> & Pick<Document, `${'find' | 'change'}${Mode}`> => Predicate.hasProperty(held, members.change)),
            () => SearchError.from({ _tag: 'Missing' }, `${mode} search target`, { query: each.toSpecifier() })(),
        ),
    );
    const answers = yield* Effect.forEach(
        scopes,
        Effect.fnUntraced(function* (scope) {
            yield* new InDesignObject({ object: scope }).document.pipe(
                Option.filter(({ windows }) => windows.length > 0),
                Option.map((document) => preserve(app, { activeDocument: document })),
                Effect.transposeOption,
            );
            return yield* Effect.try({
                try: () => {
                    const hits = scope[members.find]();
                    const matches = Predicate.isNumber(hits) ? [] : hits.map(describeMatch);
                    return { found: countItems(hits), matches, changed: change === undefined ? 0 : countItems(scope[members.change]()) };
                },
                catch: ObjectModelError.refused(`${mode} search of ${scope.toSpecifier()}`),
            });
        }, Effect.scoped),
    );
    return { found: Number.sumAll(Array.map(answers, Struct.get('found'))), changed: change === undefined ? Option.none() : Option.some(Number.sumAll(Array.map(answers, Struct.get('changed')))), matches: Array.flatMap(answers, Struct.get('matches')) };
}, Effect.scoped);
const findChange = <const M extends Mode>(
    mode: M,
    query: { readonly find?: Preferences<`find${M}Preferences`> | undefined; readonly change?: Preferences<`change${M}Preferences`> | undefined; readonly options?: Preferences<`findChange${M}Options`> | undefined; readonly within?: readonly InDesignDOMObject<unknown>[] | undefined },
) => (query.change === undefined ? search(mode, query) : InDesign.commit(`Change ${mode}`, search(mode, query)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { findChange };
