import { Array, Effect, Formatter, Number, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Jsonc } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const ENTRY = /\s*(?:(?<close>\})|\/(?<name>(?:\\.|[^\s\/<>\[\\\]\{\}])*)(?![^\s\/<>\[\]\{\}])\s*(?:(?<open>\{)|\[\s*\d+(?!\d)(?<bytes>[\s\da-f]*)\]|<\s*\d+(?!\d)(?<bytes>[\s\da-f]*)>|\((?<text>(?:\\.|[^\)\\])*)\)|\/(?<text>(?:\\.|[^\s\/<>\[\\\]\{\}])*)|(?<word>[^\s\(\)\/<>\[\]\{\}]+)))/givy;

// --- [OPERATIONS] ----------------------------------------------------------------------

const unescape = (text: string) => text.replaceAll(/\\(?<character>.)/gv, '$<character>');

// --- [TYPES] ---------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((source: string) => {
            const entries = Array.fromIterable(source.matchAll(ENTRY));
            const rest = source.slice(Number.sumAll(entries.map(([entry]) => entry.length))).trim();
            const members = entries.map(({ groups }) => {
                const { close, name = '', open, bytes, text = '', word }: Partial<Record<string, string>> = groups ?? {};
                return close === undefined ? `${Formatter.formatJson(unescape(name))}:${open ?? `${Formatter.formatJson(bytes?.replaceAll(/\s/gv, '') ?? word ?? unescape(text))},`}` : '},';
            });
            return Effect.fromResult(Jsonc.parse(`{${members.join('')}}`, { allowTrailingComma: true })).pipe(
                Effect.filterOrFail(() => rest === ''),
                Effect.mapError(() => new SchemaIssue.InvalidValue({ message: `Illustrator dictionary: ${rest === '' ? 'braces are unbalanced' : `${rest.split('\n', 1).join('')} stands where a /name and its value belong`}` })),
            );
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary };
