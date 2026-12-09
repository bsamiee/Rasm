import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import type { InDesignDOMObject, PageItem, Text } from 'adobe:indesign';
import { Array, Effect, Formatter, Function, identity, Match, Number, Option, Predicate, Record, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';
import { FindChangeMode } from '#/search/mode';

// --- [TYPES] ---------------------------------------------------------------------------

type Query = { readonly mode: typeof FindChangeMode.Type } & Record<'find' | 'change' | 'options', Option.Option<Record.ReadonlyRecord<string, unknown>>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const search = Effect.fnUntraced(function* (query: Query, scopes: readonly unknown[]) {
    const members = FindChangeMode.members(query.mode);
    const { app, NothingEnum } = yield* InDesign;
    yield* Effect.forEach(
        Record.toEntries(members.preferences),
        Effect.fnUntraced(function* ([field, member]) {
            const held = yield* Properties.saved(app[member]);
            const reset = Effect.try({ try: () => Object.assign(app, { [member]: NothingEnum.NOTHING })[member], catch: ObjectModelError.refused(`reset of ${member}`) });
            yield* Effect.acquireRelease(reset, Function.constant(Effect.flatMap(Effect.orDie(reset), (cleared) => UxpHost.restore(cleared, held))));
            yield* query[field].pipe(
                Option.map((values) => Effect.flatten(Properties.write(app[member], values))),
                Effect.transposeOption,
            );
        }),
        { discard: true },
    );
    const countItems = Match.type<number | readonly unknown[]>().pipe(Match.when(Predicate.isNumber, identity<number>), Match.orElse(Array.length));
    const spellText = Match.type<unknown>().pipe(
        Match.when(InDesign.enumerator, (special) => `<${special.toString()}>`),
        Match.when(Predicate.isString, identity<string>),
        Match.orElse(Formatter.format),
    );
    const searched = yield* Effect.forEach(scopes, (each) => (InDesign.owning(members.change)(each) ? Effect.succeed(each) : SearchError.of({ subject: `${query.mode} search target`, query: InDesign.domObject(each) ? Option.some(each.toSpecifier()) : Option.none() })));
    const found = yield* Effect.forEach(
        searched,
        Effect.fnUntraced(function* (each) {
            yield* InDesign.owner(each).pipe(
                Option.filter(({ windows }) => windows.length > 0),
                Option.map((document) => UxpHost.preserve(app, { activeDocument: document })),
                Effect.transposeOption,
            );
            const refused = ObjectModelError.refused(`${query.mode} search of ${each.toSpecifier()}`);
            const hits = yield* Effect.try({ try: () => each[members.find](), catch: refused });
            const matches = yield* Effect.try({
                try: () =>
                    Predicate.isNumber(hits)
                        ? []
                        : hits.map((hit: Text | PageItem) => {
                              const text = Option.liftPredicate(hit, InDesign.text);
                              const placed = Option.match(text, { onNone: () => Option.liftPredicate(hit, InDesign.item), onSome: ({ parentTextFrames }) => Option.filter(Array.head(parentTextFrames), InDesign.item) });
                              return {
                                  specifier: hit.toSpecifier(),
                                  text: Option.map(text, ({ contents }) => Array.ensure<unknown>(contents).map(spellText).join('')),
                                  page: placed.pipe(Option.flatMapNullishOr(Struct.get('parentPage')), Option.map(Struct.get('name'))),
                              };
                          }),
                catch: refused,
            });
            const changes = yield* query.change.pipe(Option.as(Effect.try({ try: () => countItems(each[members.change]()), catch: refused })), Effect.transposeOption);
            return { count: { matches: countItems(hits), changes }, matches };
        }, Effect.scoped),
    );
    return Struct.makeReducer({ count: Struct.makeReducer({ matches: Number.ReducerSum, changes: Option.makeReducer(Number.ReducerSum) }), matches: Array.makeReducerConcat<(typeof found)[number]['matches'][number]>() }).combineAll(found);
}, Effect.scoped);
const findChange = (query: Query, scopes: readonly InDesignDOMObject<unknown>[]) => (Option.isSome(query.change) ? InDesign.commit(`Change ${query.mode}`, search(query, scopes)) : search(query, scopes));

// --- [EXPORTS] -------------------------------------------------------------------------

export { findChange };
