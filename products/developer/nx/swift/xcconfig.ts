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

const decodeCondition = Schema.decodeUnknownOption(Schema.Struct({ key: Schema.String, value: Schema.String }));
const decodeAssignment = Schema.decodeUnknownOption(Schema.Struct({ key: Schema.String, value: Schema.String }));
const decodeInclude = Schema.decodeUnknownOption(Schema.Struct({ optional: Schema.UndefinedOr(Schema.String), path: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, rel: string): string => posix.join(isAbsolute(rel) || HOME.test(rel) ? '' : base, rel.replace(HOME, homedir()), '.');

const trimmed = (text: string, suffix: string) => (text.trimEnd().endsWith(suffix) ? text.trimEnd().slice(0, -suffix.length).trimEnd() : text.trimEnd());
const statements = (text: string) => {
    const lines = text.split(LINE_BREAK).map((line) => {
        const [stated = ''] = line.split('//', 1);
        const continued = stated.trimEnd().endsWith('\\');
        return `${trimmed(stated, '\\').trimStart()}${continued ? '\\' : ''}\n`;
    });
    return lines
        .join('')
        .replaceAll(/(?:\\\n)+/gv, ' ')
        .split('\n')
        .flatMap((line) => Array.fromNullishOr(STATEMENT.exec(line)?.groups));
};
const assign = (key: string, value: string) => ({
    name: (key.split('[', 1)[0] ?? '').trimEnd(),
    value: trimmed(value.trimStart(), ';'),
    conditions: Array.filterMap(
        key.matchAll(CONDITION),
        Filter.fromPredicateOption(({ groups }) => decodeCondition(groups)),
    ),
});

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
                onNone: () => Effect.succeed({ files: [], assignments: Option.toArray(Option.map(decodeAssignment(groups), ({ key, value }) => assign(key, value))) }),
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
    locate,
    read: (workspaceRoot: string, file: string) => read(workspaceRoot, file),
    assignments: (settings: Record.ReadonlyRecord<string, string | readonly string[]>) => Array.sortWith(Record.toEntries(settings), Struct.get(0), String.Order).map(([key, value]) => assign(key, Array.ensure(value).join(' '))),
    evaluate: (assignments: readonly Assignment[], { conditions = {}, unstated }: { readonly conditions?: Record.ReadonlyRecord<string, string>; readonly unstated: (name: string) => string | undefined }) => {
        const applicable = assignments.filter((row) => row.conditions.every(({ key, value }) => value === '*' || Glob.match(Glob.make(value), conditions[key] ?? '')));
        const expand = (text: string, below: Record.ReadonlyRecord<string, number> = {}, own?: string): Option.Option<string> => {
            const reference = REFERENCE.exec(text);
            const [name = '', ...operators] = (reference?.groups?.['round'] ?? reference?.groups?.['curly'] ?? '').split(':');
            const value = (name === 'inherited' || name === 'value') && own !== undefined ? Option.orElseSome(setting(own, below), () => '') : setting(name, below);
            const applied = Array.reduce(operators, value, (held, operator) => {
                const [, fallback] = /^default=(?<text>.*)$/sv.exec(operator) ?? [];
                const apply = OPERATORS[operator];
                return fallback === undefined ? Option.flatMap(held, (stated) => Option.fromUndefinedOr(apply?.(stated))) : Option.orElseSome(Option.filter(held, String.isNonEmpty), () => fallback);
            });
            return reference === null ? Option.some(text) : Option.flatMap(applied, (resolved) => expand(`${text.slice(0, reference.index)}${resolved}${text.slice(reference.index + reference[0].length)}`, below, own));
        };
        const setting = (name: string, below: Record.ReadonlyRecord<string, number> = {}): Option.Option<string> => {
            const at = applicable.slice(0, below[name]).findLastIndex((row) => row.name === name);
            const stated = applicable[at];
            return stated === undefined ? Option.fromUndefinedOr(name === '' ? '' : unstated(name)) : expand(stated.value, { ...below, [name]: at }, name);
        };
        return { setting: (name: string) => setting(name), expand: (text: string) => expand(text), states: (name: string) => applicable.some((row) => row.name === name) };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Xcconfig };
