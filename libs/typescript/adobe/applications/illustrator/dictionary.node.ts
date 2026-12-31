import { Array, Effect, Formatter, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Jsonc } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const ENTRY = /\s*(?:(?<close>\})|\/(?<name>(?:\\.|[^\s\/<>\[\\\]\{\}])*)(?![^\s\/<>\[\]\{\}])(?:\s*(?:(?<open>\{)|\[\s*\d+(?!\d)(?<bytes>[\s\da-f]*)\]|<\s*\d+(?!\d)(?<bytes>[\s\da-f]*)>|\((?<text>(?:\\.|[^\)\\])*)\)|(?<word>[^\s\(\)\/<>\[\]\{\}]+)))?)/gisvy;
const UTF8 = new TextDecoder();

// --- [TYPES] ---------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((source: string) => {
            const entries = Array.fromIterable(source.matchAll(ENTRY));
            const last = entries.at(-1);
            const rest = source.slice(last === undefined ? 0 : last.index + last[0].length).trim();
            const members = entries.map(({ groups }) => {
                const { close, name = '', open, bytes, text = '', word }: Partial<Record<string, string>> = groups ?? {};
                return close === undefined ? `${Formatter.formatJson(unescape(name))}:${open ?? `${Formatter.formatJson(bytes?.replaceAll(/\s/gv, '') ?? word ?? unescape(text))},`}` : '},';
            });
            return Effect.fromResult(Jsonc.parse(`{${members.join('')}}`, { allowTrailingComma: true })).pipe(
                Effect.filterOrFail(() => rest === ''),
                Effect.mapError(() => new SchemaIssue.InvalidValue({ message: `Illustrator dictionary: ${rest === '' ? 'braces are unbalanced' : `${rest.split(/[\n\r]/v, 1).join('')} stands where a /name belongs`}` })),
            );
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const unescape = (escaped: string) =>
    escaped.replaceAll(/(?<octals>(?:\\[0-7]{3})+)|\\(?<character>.)/gsv, (_escape, octals: string | undefined, character: string | undefined) => (octals === undefined ? (character ?? '') : UTF8.decode(Uint8Array.from(octals.slice(1).split('\\'), (octal) => Number.parseInt(octal, 8)))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary };
