import { homedir } from 'node:os';
import { isAbsolute, posix, resolve } from 'node:path';
import { Array, Cause, Effect, FileSystem, Filter, Function, Iterable, Option, pipe, Record, Schema, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOME = /^~(?=\/|$)/v;
const KEY = /^(?<name>[A-Z_a-z]\w*)(?<conditions>(?:\[[^=\]]+=[^\]]*\])*)$/v;
const CONDITION = /\[(?<key>[^=\]]+)=(?<value>[^\]]*)\]/gvy;
const COMMENT = /\/\/.*/gv;
const STATEMENT =
    /^[\s--[\n\r\u{2028}\u{2029}]]*(?:#include(?<optional>\?)?[\s--[\n\r\u{2028}\u{2029}]]*"(?<path>[^\n\r"\u{2028}\u{2029}]+)"[\s--[\n\r\u{2028}\u{2029}]]*|(?<key>[A-Z_a-z]\w*(?:\[[^\n\r\]\u{2028}\u{2029}]*\])*)[\s--[\n\r\u{2028}\u{2029}]]*=[\s--[\n\r\u{2028}\u{2029}]]*(?:(?<value>\S(?:.*?\S)??)[\s--[\n\r\u{2028}\u{2029}]]*)??(?:;[\s--[\n\r\u{2028}\u{2029}]]*)?)$/gmv;
const MACRO = /\$[\(\{](?<name>\w*)[\)\}]/gv;
const EXPANSION_DEPTH = 8;

// --- [MODELS] --------------------------------------------------------------------------

const decodeKey = Schema.decodeUnknownOption(Schema.Struct({ name: Schema.String, conditions: Schema.String }));
const decodePair = Schema.decodeUnknownOption(Schema.Struct({ key: Schema.String, value: Schema.String.pipe(Schema.withDecodingDefaultType(Effect.succeed(''))) }));
const decodeInclude = Schema.decodeUnknownOption(Schema.Struct({ optional: Schema.UndefinedOr(Schema.String), path: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, rel: string): string => posix.join(isAbsolute(rel) || HOME.test(rel) ? '' : base, rel.replace(HOME, homedir()), '.');

const parse = (setting: string, raw: string | readonly string[]) =>
    Option.map(decodeKey(KEY.exec(setting)?.groups), ({ name, conditions }) => ({
        name,
        conditions: Record.fromIterableWith(
            Array.filterMap(
                conditions.matchAll(CONDITION),
                Filter.fromPredicateOption(({ groups }) => decodePair(groups)),
            ),
            ({ key, value }) => [key, value],
        ),
        value: Array.ensure(raw).join(' '),
    }));

const expand = (text: string, valueOf: (name: string) => string | undefined): string | undefined =>
    pipe(
        Iterable.unfold(text, (current) => Option.some([current, current.replaceAll(MACRO, (reference, name: string) => (name === '' ? '' : (valueOf(name) ?? reference)))] as const)),
        Iterable.take(EXPANSION_DEPTH + 1),
        Iterable.findFirst((current) => current.search(MACRO) === -1),
        Option.getOrUndefined,
    );

const layers = (
    workspaceRoot: string,
    file: string,
    includer?: string,
    ancestors: ReadonlySet<string> = new Set([file]),
): Effect.Effect<readonly { readonly path: string; readonly includer: string | undefined; readonly assignments: Option.Option.Value<ReturnType<typeof parse>>[] }[], Cause.UnknownError, FileSystem.FileSystem> =>
    Effect.flatMap(FileSystem.FileSystem, (fs) =>
        fs.readFileString(resolve(workspaceRoot, file)).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')),
            Effect.mapBoth({ onFailure: (error) => new Cause.UnknownError(error, `${file} unreadable ${error.message}`), onSuccess: (text) => text.replaceAll(COMMENT, '').matchAll(STATEMENT).map(Struct.get('groups')).toArray() }),
            Effect.flatMap((statements) =>
                Effect.filter(
                    Array.filterMap(
                        statements,
                        Filter.fromPredicateOption((groups) =>
                            decodeInclude(groups).pipe(
                                Option.map(({ optional, path }) => ({ optional, target: locate(posix.dirname(file), path) })),
                                Option.filter(({ target }) => !ancestors.has(target)),
                            ),
                        ),
                    ),
                    ({ optional, target }) => (optional === undefined ? Effect.succeed(true) : fs.exists(resolve(workspaceRoot, target)).pipe(Effect.orElseSucceed(Function.constFalse))),
                ).pipe(
                    Effect.flatMap(Effect.forEach(({ target }) => layers(workspaceRoot, target, file, ancestors.union(new Set([target]))))),
                    Effect.map((included) => [
                        ...included.flat(),
                        {
                            path: file,
                            includer,
                            assignments: Array.filterMap(
                                statements,
                                Filter.fromPredicateOption((groups) => Option.flatMap(decodePair(groups), ({ key, value }) => parse(key, value))),
                            ),
                        },
                    ]),
                ),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Xcconfig = {
    locate,
    expand,
    layers,
    assignments: (settings: Record.ReadonlyRecord<string, string | readonly string[]>) =>
        Array.filterMap(
            Array.sortWith(Record.toEntries(settings), Struct.get(0), String.Order),
            Filter.fromPredicateOption(([key, value]) => parse(key, value)),
        ),
    setting: (workspaceRoot: string, file: string, setting: string) =>
        layers(workspaceRoot, file).pipe(
            Effect.map((found) =>
                Record.fromIterableWith(
                    found.flatMap(Struct.get('assignments')).filter(({ conditions }) => Record.isEmptyReadonlyRecord(conditions)),
                    ({ name, value }) => [name, value],
                ),
            ),
            Effect.map((values) => Option.flatMapNullishOr(Record.get(values, setting), (raw) => expand(raw, (name) => values[name] ?? ''))),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Xcconfig };
