import { ObjectModelError } from '@rasm/object-model/errors';
import { preserve } from '@rasm/object-model/preserve';
import { SearchError } from '@rasm/search/errors';
import type { InDesignDOMObject, PageItem, Text } from 'adobe:indesign';
import { Array, Effect, Formatter, Function, identity, Iterable, Match, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
import { InDesign } from '#/application';
import { Properties } from '#/properties';

// --- [TYPES] ---------------------------------------------------------------------------

const Fields = Schema.OptionFromOptionalKey(Schema.Record(Schema.String, Schema.Unknown));

class FindChange extends Schema.Opaque<FindChange>()(Schema.Struct({ mode: Schema.Literals(['Text', 'Grep', 'Glyph', 'Object', 'Color', 'Transliterate']), ...Struct.Record(['find', 'options', 'change'], Fields) })) {
    static readonly run = (request: FindChange, scopes: readonly InDesignDOMObject<unknown>[]) => (Option.isSome(request.change) ? InDesign.commit(`Change ${request.mode}`, search(request, scopes)) : search(request, scopes));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const countItems = Match.type<number | readonly unknown[]>().pipe(Match.when(Predicate.isNumber, identity<number>), Match.orElse(Array.length));
const spellText = Match.type<unknown>().pipe(
    Match.when(InDesign.isEnumerator, (special) => `<${special.toString()}>`),
    Match.when(Predicate.isString, identity<string>),
    Match.orElse(Formatter.format),
);
const search = Effect.fnUntraced(function* (query: FindChange, scopes: readonly unknown[]) {
    const { mode } = query;
    const members = { find: `find${mode}`, change: `change${mode}`, preferences: { find: `find${mode}Preferences`, options: `findChange${mode}Options`, change: `change${mode}Preferences` } } as const;
    const { app, NothingEnum } = yield* InDesign;
    yield* Effect.forEach(
        Record.toEntries(members.preferences),
        Effect.fnUntraced(function* ([field, member]) {
            const held = yield* Properties.saved(app[member]);
            const reset = Effect.try({ try: () => Object.assign(app, { [member]: NothingEnum.NOTHING })[member], catch: ObjectModelError.refused(`reset of ${member}`) });
            yield* Effect.acquireRelease(reset, Function.constant(Effect.flatMap(Effect.orDie(reset), (cleared) => preserve(cleared, {}, held).pipe(Effect.scoped, Effect.orDie))));
            yield* query[field].pipe(
                Option.map((values) => Effect.flatten(Properties.write(app[member], values))),
                Effect.transposeOption,
            );
        }),
        { discard: true },
    );
    const searched = yield* Effect.forEach(scopes, (each) => (InDesign.owning(members.change)(each) ? Effect.succeed(each) : SearchError.of({ subject: `${mode} search target`, query: InDesign.isDomObject(each) ? Option.some(each.toSpecifier()) : Option.none() })));
    const found = yield* Effect.forEach(
        searched,
        Effect.fnUntraced(function* (each) {
            yield* InDesign.owner(each).pipe(
                Option.filter(({ windows }) => windows.length > 0),
                Option.map((document) => preserve(app, { activeDocument: document })),
                Effect.transposeOption,
            );
            const refused = ObjectModelError.refused(`${mode} search of ${each.toSpecifier()}`);
            const hits = yield* Effect.try({ try: () => each[members.find](), catch: refused });
            const matches = yield* Effect.try({
                try: () =>
                    Predicate.isNumber(hits)
                        ? []
                        : hits.map((hit: Text | PageItem) => {
                              const text = Option.liftPredicate(hit, InDesign.isText);
                              const placed = Option.match(text, { onNone: () => Option.liftPredicate(hit, InDesign.isPageItem), onSome: ({ parentTextFrames }) => Option.filter(Array.head(parentTextFrames), InDesign.isPageItem) });
                              return { specifier: hit.toSpecifier(), text: Option.map(text, ({ contents }) => Array.ensure<unknown>(contents).map(spellText).join('')), page: placed.pipe(Option.flatMapNullishOr(Struct.get('parentPage')), Option.map(Struct.get('name'))) };
                          }),
                catch: refused,
            });
            const changes = yield* query.change.pipe(Option.as(Effect.try({ try: () => countItems(each[members.change]()), catch: refused })), Effect.transposeOption);
            return { count: { matches: countItems(hits), changes }, matches };
        }, Effect.scoped),
    );
    return { count: Struct.makeReducer({ matches: Number.ReducerSum, changes: Option.makeReducer(Number.ReducerSum) }).combineAll(Iterable.map(found, Struct.get('count'))), matches: Array.flatMap(found, Struct.get('matches')) };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FindChange };
