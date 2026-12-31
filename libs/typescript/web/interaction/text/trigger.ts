import { Array, Function, Option, Order, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const boundaries = { start: '^', line: String.raw`(?<=^|\n)`, word: String.raw`(?<=^|[\s\p{Ps}\p{Pi}"'\uFFFC])`, anywhere: '' };

// --- [TYPES] ---------------------------------------------------------------------------

const Rule = Schema.Struct({ sign: Schema.NonEmptyString, position: Schema.optionalKey(Schema.Literals(['start', 'line', 'word', 'anywhere'])), characters: Schema.optionalKey(Schema.String), maxWords: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))), maxLength: Schema.optionalKey(Schema.Natural) });
const Match = Schema.Struct({ sign: Schema.String, query: Schema.String, start: Schema.Natural, end: Schema.Natural });

// --- [OPERATIONS] ----------------------------------------------------------------------

const compile = Function.memoize(({ sign, position = 'word', characters = String.raw`\p{L}\p{N}\p{M}_\-.`, maxWords = 1, maxLength }: typeof Rule.Type) => {
    const word = `[${characters}]+`;
    const query = `(?:${word}(?: ${word}){0,${maxWords - 1}}${maxWords > 1 ? ' ?' : ''})?`;
    return { sign, before: new RegExp(`^.*${boundaries[position]}(?<all>${RegExp.escape(sign)}(?=.{0,${maxLength ?? ''}}$)(?<query>${query}))$`, 'sv'), after: new RegExp(`^(?:${word})?`, 'v') };
});

const halfWidth = (text: string): string => text.replaceAll(/[\u{FF01}-\u{FF5E}]/gv, (character) => character.normalize('NFKC'));

const TextTrigger = {
    Rule,
    Match,
    match: (text: string, caret: number, rules: readonly (typeof Rule.Type)[]): Option.Option<typeof Match.Type> => {
        const before = halfWidth(text.slice(0, caret));
        const after = halfWidth(text.slice(caret));
        const matches = rules.map(compile).flatMap(({ sign, ...patterns }) => {
            const { all = '', query = '' } = patterns.before.exec(before)?.groups ?? {};
            const rest = query === '' ? '' : (patterns.after.exec(after)?.[0] ?? '');
            return all === '' ? [] : [{ sign, query: query + rest, start: caret - all.length, end: caret + rest.length }];
        });
        return Array.match(matches, {
            onEmpty: () => Option.none(),
            onNonEmpty: (candidates) =>
                Option.some(
                    Array.max(
                        candidates,
                        Order.mapInput(Order.Number, ({ start }: typeof Match.Type) => start),
                    ),
                ),
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextTrigger };
