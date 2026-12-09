import { Effect, Option, Record, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = string | { readonly [name: string]: Value };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ESCAPED = /\\(?<escaped>.)/gu;
const TOKEN = /\/(?<name>(?:\\.|[^\s\\/{}[\]<>])*)|(?<open>\{)|(?<close>\})|\[\s*\d+(?<bytes>[\da-f\s]*)\]|<\s*\d+(?<bytes>[\da-f\s]*)>|\((?<text>(?:\\.|[^\\)])*)\)|(?<word>[^\s/{}[\]()<>]+)/giu;

// --- [MODELS] --------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((text: string) => Effect.fromResult(entries(text.matchAll(TOKEN))).pipe(Effect.mapError((detail) => new SchemaIssue.InvalidValue({ message: `Illustrator dictionary: ${detail}` }, text)))),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = (tokens: Iterator<RegExpExecArray, undefined>): Result.Result<Readonly<Record<string, Value>>, string> =>
    Result.map(
        Result.all(
            Iterator.from({
                next: (): IteratorResult<Result.Result<readonly [string, Value], string>, undefined> =>
                    Option.fromUndefinedOr(tokens.next().value).pipe(
                        Option.filter((head) => head.groups?.['close'] === undefined),
                        Option.match({
                            onNone: () => ({ done: true, value: undefined }),
                            onSome: (head) => {
                                const name = head.groups?.['name'];
                                const value = name === undefined ? undefined : tokens.next().value?.groups;
                                return {
                                    done: false,
                                    value:
                                        name === undefined || value === undefined
                                            ? Result.fail(`${head[0]} stands where a /name and its value belong`)
                                            : Result.map(
                                                  value['open'] === undefined ? Result.succeed<Value>(value['bytes']?.replaceAll(/\s/gu, '') ?? (value['text'] ?? value['name'])?.replaceAll(ESCAPED, '$<escaped>') ?? value['word'] ?? '') : entries(tokens),
                                                  (parsed) => [name.replaceAll(ESCAPED, '$<escaped>'), parsed] as const,
                                              ),
                                };
                            },
                        }),
                    ),
            }),
        ),
        Record.fromEntries,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary };
