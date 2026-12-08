import { Effect, Formatter, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = string | { readonly [name: string]: Value };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ESCAPED = /\\(?<escaped>.)/gu;
const TOKEN = /\/(?<name>(?:\\.|[^\s\\/{}[\]<>])*)|(?<open>\{)|(?<close>\})|\[\s*\d+(?<bytes>[\da-f\s]*)\]|<\s*\d+(?<bytes>[\da-f\s]*)>|\((?<text>(?:\\.|[^\\)])*)\)|(?<word>[^\s/{}[\]()<>]+)/giu;

// --- [MODELS] --------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((text: string) => Effect.try({ try: () => entries(text.matchAll(TOKEN)), catch: (cause) => new SchemaIssue.InvalidValue({ message: `Expected an Illustrator dictionary: ${Formatter.format(cause)}` }, text) })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = (tokens: Iterator<RegExpExecArray, undefined>): Readonly<Record<string, Value>> =>
    Record.fromEntries(
        Iterator.from({
            next: (): IteratorResult<readonly [string, Value], undefined> => {
                const head = tokens.next().value;
                const name = head?.groups?.['name'];
                const value = name === undefined ? undefined : tokens.next().value?.groups;
                if (head === undefined || head.groups?.['close'] !== undefined) {
                    return { done: true, value: undefined };
                }
                if (name === undefined || value === undefined) {
                    throw new SyntaxError(`${head[0]} stands where a /name and its value belong`);
                }
                return { done: false, value: [name.replaceAll(ESCAPED, '$<escaped>'), value['open'] === undefined ? (value['bytes']?.replaceAll(/\s/gu, '') ?? (value['text'] ?? value['name'])?.replaceAll(ESCAPED, '$<escaped>') ?? value['word'] ?? '') : entries(tokens)] };
            },
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary };
