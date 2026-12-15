import { Effect, Record, Result, Schema, SchemaGetter, SchemaIssue, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = string | { readonly [name: string]: Value };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ESCAPED = /\\(?<escaped>.)/gv;
const TOKEN = /(?<token>\/(?<name>(?:\\.|[^\s\/<>\[\\\]\{\}])*)|(?<open>\{)|(?<close>\})|\[\s*\d+(?!\d)(?<bytes>[\s\da-f]*)\]|<\s*\d+(?!\d)(?<bytes>[\s\da-f]*)>|\((?<text>(?:\\.|[^\)\\])*)\)|(?<word>[^\s\(\)\/<>\[\]\{\}]+)|(?<invalid>\S))\s*/givy;

// --- [MODELS] --------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((text: string) => Effect.fromResult(entries(text.trimStart().matchAll(TOKEN), 'eof')).pipe(Effect.mapError((detail) => new SchemaIssue.InvalidValue({ message: `Illustrator dictionary: ${detail}` }, text)))),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = (tokens: Iterator<RegExpExecArray, undefined>, end: 'eof' | 'brace'): Result.Result<Readonly<Record<string, Value>>, string> =>
    Result.map(
        Result.all(
            Iterator.from({
                next: (): IteratorResult<Result.Result<readonly [string, Value], string>, undefined> =>
                    UndefinedOr.match(tokens.next().value, {
                        onUndefined: () => (end === 'eof' ? { done: true, value: undefined } : { done: false, value: Result.fail('Unclosed dictionary') }),
                        onDefined: (head) => {
                            const name = head.groups?.['name'];
                            const value = name === undefined ? undefined : tokens.next().value?.groups;
                            return head.groups?.['close'] !== undefined && end === 'brace'
                                ? { done: true, value: undefined }
                                : {
                                      done: false,
                                      value:
                                          name === undefined || value === undefined || value['close'] !== undefined || value['invalid'] !== undefined
                                              ? Result.fail(`${head.groups?.['token'] ?? head[0]} stands where a /name and its value belong`)
                                              : Result.map(
                                                    value['open'] === undefined ? Result.succeed<Value>(value['bytes']?.replaceAll(/\s/gv, '') ?? (value['text'] ?? value['name'])?.replaceAll(ESCAPED, '$<escaped>') ?? value['word'] ?? '') : entries(tokens, 'brace'),
                                                    (parsed) => [name.replaceAll(ESCAPED, '$<escaped>'), parsed] as const,
                                                ),
                                  };
                        },
                    }),
            }),
        ),
        Record.fromEntries,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary };
