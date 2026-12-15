import { homedir } from 'node:os';
import { isAbsolute, posix, resolve } from 'node:path';
import { Array, Cause, Effect, FileSystem, Function, Option, Predicate, Record, String, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Assignment {
    readonly name: string;
    readonly conditions: Record.ReadonlyRecord<string, string>;
    readonly value: string;
}

interface Layer {
    readonly path: string;
    readonly includer: string | undefined;
    readonly assignments: readonly Assignment[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASSIGNMENT_KEY = /^(?<name>[A-Z_a-z]\w*)(?<conditions>(?:\[[^=\]]+=[^\]]*\])*)$/v;
const CONDITION_PAIR = /\[(?<key>[^=\]]+)=(?<value>[^\]]*)\]/gvy;
const INCLUDE_LINE = /^\s*#include(?<optional>\?)?\s*"(?<path>[^"]+)"\s*$/v;
const ASSIGNMENT_LINE = /^\s*(?<key>[A-Z_a-z]\w*(?:\[[^\]]*\])*)\s*=\s*(?:(?<value>\S(?:.*?\S)??)\s*)??(?:;\s*)?$/v;
const MACRO_REF = /\$[\(\{](?<name>\w*)[\)\}]/gv;
const EXPANSION_DEPTH = 8;

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, rel: string): string => {
    const expanded = rel.replace(/^~(?=\/|$)/v, homedir());
    const normalized = isAbsolute(expanded) ? posix.normalize(expanded) : posix.normalize(posix.join(base, expanded));
    return normalized.replace(/(?<=[^\n\r\/\u{2028}\u{2029}]|(?:^|[\n\r\u{2028}\u{2029}])\/)\/+$/v, '') || '.';
};

const parse = (key: string, raw: string | readonly string[]): readonly Assignment[] => {
    const matched = ASSIGNMENT_KEY.exec(key)?.groups;
    return matched?.['name'] === undefined ? [] : [{ name: matched['name'], conditions: Record.fromEntries([...(matched['conditions'] ?? '').matchAll(CONDITION_PAIR)].map(({ groups }) => [groups?.['key'] ?? '', groups?.['value'] ?? ''] as const)), value: Predicate.isString(raw) ? raw : raw.join(' ') }];
};

const expand = (text: string, valueOf: (name: string) => string | undefined, depth: number = EXPANSION_DEPTH): string | undefined => {
    const names = Array.dedupe([...text.matchAll(MACRO_REF)].map(({ groups }) => groups?.['name'] ?? ''));
    const expanded = new Map(
        names.flatMap((name) => {
            const inner = name === '' || depth <= 0 ? undefined : valueOf(name);
            const value = name === '' ? '' : UndefinedOr.map(inner, (held) => expand(held, valueOf, depth - 1));
            return value === undefined ? [] : [[name, value] as const];
        }),
    );
    return expanded.size === names.length ? text.replaceAll(MACRO_REF, (_, name: string) => expanded.get(name) ?? '') : undefined;
};

const layers = Effect.fnUntraced(function* (workspaceRoot: string, file: string, includer?: string, seen: ReadonlySet<string> = new Set()): Effect.fn.Return<readonly Layer[], Cause.UnknownError, FileSystem.FileSystem> {
    const fs = yield* FileSystem.FileSystem;
    const present = !seen.has(file) && (yield* fs.exists(resolve(workspaceRoot, file)).pipe(Effect.orElseSucceed(Function.constFalse)));
    return yield* present
        ? Effect.gen(function* () {
              const text = yield* fs.readFileString(resolve(workspaceRoot, file)).pipe(Effect.mapError((error) => new Cause.UnknownError(error, `${file} unreadable ${error.message}`)));
              const lines = text.split(/\r?\n/v).map((line) => (line.includes('//') ? line.slice(0, line.indexOf('//')) : line));
              const nextSeen = seen.union(new Set([file]));
              const includes = yield* Effect.forEach(
                  lines.flatMap((line) => Array.fromNullishOr(INCLUDE_LINE.exec(line)?.groups).flatMap(({ optional, path }) => (path === undefined ? [] : [{ optional: optional !== undefined, target: locate(posix.dirname(file), path) }]))),
                  ({ optional, target }) => (optional ? fs.exists(resolve(workspaceRoot, target)).pipe(Effect.orElseSucceed(Function.constFalse)) : Effect.succeed(true)).pipe(Effect.flatMap((found) => (found ? layers(workspaceRoot, target, file, nextSeen) : Effect.succeed([])))),
              );
              const own = lines.flatMap((line) => Array.fromNullishOr(ASSIGNMENT_LINE.exec(line)?.groups).flatMap(({ key, value }) => (key === undefined ? [] : parse(key, value ?? ''))));
              return [...includes.flat(), { path: file, includer, assignments: own }];
          })
        : Effect.succeed(seen.has(file) ? [] : [{ path: file, includer, assignments: [] }]);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Xcconfig = {
    locate,
    expand,
    layers,
    assignments: (settings: Record.ReadonlyRecord<string, string | readonly string[]>): readonly Assignment[] =>
        Record.toEntries(settings)
            .toSorted(([a], [b]) => String.Order(a, b))
            .flatMap(([key, value]) => parse(key, value)),
    setting: Effect.fnUntraced(function* (workspaceRoot: string, file: string, name: string) {
        const unconditional = (yield* layers(workspaceRoot, file)).flatMap(Struct.get('assignments')).filter(({ conditions }) => Record.isEmptyReadonlyRecord(conditions));
        const valueOf = (key: string) => unconditional.findLast((assignment) => assignment.name === key)?.value;
        return Option.fromUndefinedOr(valueOf(name)).pipe(Option.flatMapNullishOr((raw) => expand(raw, (key) => valueOf(key) ?? '')));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Xcconfig };
