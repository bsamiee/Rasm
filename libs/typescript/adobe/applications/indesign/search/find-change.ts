import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/unmatched';
import { UxpHost } from '@rasm/uxp/host';
import type { InDesignDOMObject, PageItem, Text } from 'adobe:indesign';
import { Array, Effect, Formatter, Function, identity, Match, Number, Option, Predicate, Record, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { saved, write } from '#/scripting/properties';
import { FindChangeMode, type Matches } from '#/search/records.shared';

// --- [TYPES] ---------------------------------------------------------------------------

type Query = { readonly mode: typeof FindChangeMode.Type } & Record<'find' | 'change' | 'options', Option.Option<Record.ReadonlyRecord<string, unknown>>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const search = Effect.fnUntraced(function* (query: Query, scopes: readonly unknown[]) {
    const members = FindChangeMode.members(query.mode);
    const host = yield* InDesign;
    const { app, enumerator } = host;
    yield* Effect.forEach(
        Record.toEntries(members.preferences),
        Effect.fnUntraced(function* ([field, member]) {
            const held = yield* saved(app[member]);
            const reset = Effect.try({ try: () => Object.assign(app, { [member]: host.NothingEnum.NOTHING })[member], catch: HostError.refused(`reset of ${member}`) });
            yield* Effect.acquireRelease(reset, Function.constant(Effect.flatMap(Effect.orDie(reset), (cleared) => UxpHost.restore(cleared, held))));
            yield* Option.match(query[field], { onNone: () => Effect.void, onSome: (values) => Effect.flatten(write(app[member], values)) });
        }),
        { discard: true },
    );
    const countItems = Match.type<number | readonly unknown[]>().pipe(Match.when(Predicate.isNumber, identity<number>), Match.orElse(Array.length));
    const spellText = Match.type<unknown>().pipe(
        Match.when(enumerator, (special) => `<${special.toString()}>`),
        Match.when(Predicate.isString, identity<string>),
        Match.orElse(Formatter.format),
    );
    const searched = yield* Effect.forEach(scopes, (each) => (host.owning(members.change)(each) ? Effect.succeed(each) : Unmatched.of({ subject: `${query.mode} search target`, query: host.domObject(each) ? Option.some(each.toSpecifier()) : Option.none() })));
    const describe = (hit: Text | PageItem) => {
        const text = Option.liftPredicate(hit, host.text);
        const placed = Option.match(text, { onNone: () => Option.liftPredicate(hit, host.item), onSome: ({ parentTextFrames }) => Option.filter(Array.head(parentTextFrames), host.item) });
        return {
            specifier: hit.toSpecifier(),
            text: Option.map(text, ({ contents }) => Array.ensure<unknown>(contents).map(spellText).join('')),
            page: placed.pipe(Option.flatMapNullishOr(Struct.get('parentPage')), Option.map(Struct.get('name'))),
        };
    };
    const found = yield* Effect.forEach(
        searched,
        Effect.fnUntraced(function* (each) {
            yield* host.owner(each).pipe(
                Option.filter(({ windows }) => windows.length > 0),
                Option.map((document) => UxpHost.preserve(app, { activeDocument: document })),
                Effect.transposeOption,
            );
            const refused = HostError.refused(`${query.mode} search of ${each.toSpecifier()}`);
            const hits = yield* Effect.try({ try: () => each[members.find](), catch: refused });
            const matches = yield* Effect.try({ try: () => (Predicate.isNumber(hits) ? [] : hits.map(describe)), catch: refused });
            const changes = yield* query.change.pipe(Option.as(Effect.try({ try: () => countItems(each[members.change]()), catch: refused })), Effect.transposeOption);
            return { count: { matches: countItems(hits), changes }, matches };
        }, Effect.scoped),
    );
    return Struct.makeReducer({ count: Struct.makeReducer({ matches: Number.ReducerSum, changes: Option.makeReducer(Number.ReducerSum) }), matches: Array.makeReducerConcat<(typeof Matches.Type)['matches'][number]>() }).combineAll(found);
}, Effect.scoped);
const findChange = (query: Query, scopes: readonly InDesignDOMObject<unknown>[]) => (Option.isSome(query.change) ? InDesign.commit(`Change ${query.mode}`, search(query, scopes)) : search(query, scopes));

// --- [EXPORTS] -------------------------------------------------------------------------

export { findChange, search };
