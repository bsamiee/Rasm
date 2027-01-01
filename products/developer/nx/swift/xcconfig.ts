import { homedir } from 'node:os';
import { isAbsolute, posix, resolve } from 'node:path';
import { Array, Cause, Effect, FileSystem, Filter, Function, Glob, Option, Record, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const CONDITION = /\[(?<key>[^=\[\]]+)=(?<value>[^\[\]]*)\]/gv;
const HOME = /^~(?=\/|$)/v;
const LINE_BREAK = /\r\n|[\n\r\u{2028}\u{2029}]/v;
const REFERENCE = /\$(?:\((?<round>[^$\(\)]*)\)|\{(?<curly>[^$\{\}]*)\})/v;
const STATEMENT = /^(?:#[\t ]*include(?<optional>\?)?[\t ]*"(?<path>[^"]+)"|(?<key>[A-Z_a-z][^=\[]*(?:\[[^\[\]]*\][^=\[]*)*)=(?<value>.*))$/v;

const OPERATORS: Record.ReadonlyRecord<string, (value: string) => string> = {
    base: (value) => posix.basename(value, posix.extname(value)),
    dir: (value) => posix.join(posix.dirname(value), '/'),
    file: (value) => posix.basename(value),
    identifier: (value) => value.replaceAll(/^\d|\W/gv, '_'),
    lower: String.toLowerCase,
    not: (value) => (value === 'YES' ? 'NO' : 'YES'),
    rfc1034identifier: (value) => value.replaceAll(/^\d|[^\-0-9A-Za-z]/gv, '-'),
    standardizepath: (value) =>
        posix.isAbsolute(value)
            ? posix.join(value, '.')
            : value
                  .split('/')
                  .filter((part) => part !== '' && part !== '.')
                  .join('/'),
    suffix: posix.extname,
    truncatedversion: (value) => value.split('.').slice(0, 3).join('.'),
    upper: String.toUpperCase,
};

// --- [TYPES] ---------------------------------------------------------------------------

type Assignment = ReturnType<typeof assign>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInclude = Schema.decodeUnknownOption(Schema.Struct({ optional: Schema.UndefinedOr(Schema.String), path: Schema.String }));
const decodePair = Schema.decodeUnknownOption(Schema.Struct({ key: Schema.String, value: Schema.String }));

const locate = (base: string, rel: string): string => posix.join(isAbsolute(rel) || HOME.test(rel) ? '' : base, rel.replace(HOME, homedir()), '.');
const trimSuffix = (text: string, suffix: string) => (text.trimEnd().endsWith(suffix) ? text.trimEnd().slice(0, -suffix.length).trimEnd() : text.trimEnd());

const assign = (key: string, value: string) => ({
    name: (key.split('[', 1)[0] ?? '').trimEnd(),
    value: trimSuffix(value.trimStart(), ';'),
    conditions: Array.filterMap(
        key.matchAll(CONDITION),
        Filter.fromPredicateOption(({ groups }) => decodePair(groups)),
    ),
});

const statements = (text: string) => {
    const lines = text.split(LINE_BREAK).map((line) => {
        const [statement = ''] = line.split('//', 1);
        const isContinued = statement.trimEnd().endsWith('\\');
        return `${trimSuffix(statement, '\\').trimStart()}${isContinued ? '\\' : ''}\n`;
    });
    return lines
        .join('')
        .replaceAll(/(?:\\\n)+/gv, ' ')
        .split('\n')
        .flatMap((line) => Array.fromNullishOr(STATEMENT.exec(line)?.groups));
};

const read = (
    workspaceRoot: string,
    file: string,
    includer?: string,
    ancestors: ReadonlySet<string> = new Set([file]),
): Effect.Effect<{ readonly files: readonly { readonly path: string; readonly includer: string | undefined }[]; readonly assignments: readonly Assignment[] }, Cause.UnknownError, FileSystem.FileSystem> =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(resolve(workspaceRoot, file)).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')),
            Effect.mapError((error) => new Cause.UnknownError(error, `${file} unreadable ${error.message}`)),
        );
        const parts = yield* Effect.forEach(statements(text), (groups) =>
            Option.match(decodeInclude(groups), {
                onNone: () => Effect.succeed({ files: [], assignments: Option.toArray(Option.map(decodePair(groups), ({ key, value }) => assign(key, value))) }),
                onSome: Effect.fnUntraced(function* ({ optional, path }) {
                    const target = locate(posix.dirname(file), path);
                    const present = !ancestors.has(target) && (optional === undefined || (yield* fs.exists(resolve(workspaceRoot, target)).pipe(Effect.orElseSucceed(Function.constFalse))));
                    return present ? yield* read(workspaceRoot, target, file, ancestors.union(new Set([target]))) : { files: [], assignments: [] };
                }),
            }),
        );
        return { files: [{ path: file, includer }, ...parts.flatMap(Struct.get('files'))], assignments: parts.flatMap(Struct.get('assignments')) };
    });

const Xcconfig = {
    sdk: 'macosx',
    assignments: (settings: Record.ReadonlyRecord<string, string | readonly string[]>) => Array.sortWith(Record.toEntries(settings), Struct.get(0), String.Order).map(([key, value]) => assign(key, Array.ensure(value).join(' '))),
    evaluate: (assignments: readonly Assignment[], { conditions = {}, unstated }: { readonly conditions?: Record.ReadonlyRecord<string, string>; readonly unstated: (name: string) => string | undefined }) => {
        const applicable = assignments.filter((row) => row.conditions.every(({ key, value }) => value === '*' || Glob.match(Glob.make(value), conditions[key] ?? '')));
        const expand = (text: string, below: Record.ReadonlyRecord<string, number> = {}, own?: string): Option.Option<string> => {
            const reference = REFERENCE.exec(text);
            const [name = '', ...operators] = (reference?.groups?.['round'] ?? reference?.groups?.['curly'] ?? '').split(':');
            const value = (name === 'inherited' || name === 'value') && own !== undefined ? Option.orElseSome(setting(own, below), () => '') : setting(name, below);
            const expansion = Array.reduce(operators, value, (result, operator) => {
                const [, fallback] = /^default=(?<text>.*)$/sv.exec(operator) ?? [];
                const apply = OPERATORS[operator];
                return fallback === undefined ? Option.flatMap(result, (content) => Option.fromUndefinedOr(apply?.(content))) : Option.orElseSome(Option.filter(result, String.isNonEmpty), () => fallback);
            });
            return reference === null ? Option.some(text) : Option.flatMap(expansion, (resolved) => expand(`${text.slice(0, reference.index)}${resolved}${text.slice(reference.index + reference[0].length)}`, below, own));
        };
        const setting = (name: string, below: Record.ReadonlyRecord<string, number> = {}): Option.Option<string> => {
            const index = applicable.slice(0, below[name]).findLastIndex((row) => row.name === name);
            const assignment = applicable[index];
            return assignment === undefined ? Option.fromUndefinedOr(name === '' ? '' : unstated(name)) : expand(assignment.value, { ...below, [name]: index }, name);
        };
        return { setting: (name: string) => setting(name), expand: (text: string) => expand(text), states: (name: string) => applicable.some((row) => row.name === name) };
    },
    locate,
    read: (workspaceRoot: string, file: string) => read(workspaceRoot, file),
    releaseFlags: (files: readonly { readonly assignments: readonly Assignment[] }[]) => Option.toArray(Xcconfig.evaluate(files.flatMap(Struct.get('assignments')), { conditions: { config: 'Release' }, unstated: Function.constUndefined }).setting('SWIFT_OPTIMIZATION_LEVEL')).flatMap((level) => ['-Xswiftc', level]),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Xcconfig };
