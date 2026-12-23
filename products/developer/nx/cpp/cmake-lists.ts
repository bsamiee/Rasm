import { globSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Iterable, Option, Predicate, Record, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = '{workspaceRoot}';
const SYSTEMS: Record.ReadonlyRecord<string, readonly (typeof NxWorkspace.Platform.Type)[]> = { APPLE: ['darwin'], LINUX: ['linux'], UNIX: ['darwin', 'linux'], WIN32: ['win32'], linux: ['linux'], osx: ['darwin'], windows: ['win32'] };
const NEGATING = new Set(['NOT', 'not', '!']);
const LOOSENING = new Set(['OR', '|', ',', '(']);
const ENCLOSING: Record.ReadonlyRecord<string, (outer: Enclosure, words: readonly string[]) => Enclosure> = {
    if: (outer, words) => ({ ...outer, conditions: [...outer.conditions, words] }),
    elseif: (outer, words) => ({ ...outer, conditions: [...outer.conditions.slice(0, -1), words] }),
    else: (outer) => ({ ...outer, conditions: [...outer.conditions.slice(0, -1), []] }),
    endif: (outer) => ({ ...outer, conditions: outer.conditions.slice(0, -1) }),
    ...Record.fromIterableWith(['function', 'macro'], (name) => [name, (outer: Enclosure, [defined = '']: readonly string[]) => ({ ...outer, definition: defined.toLowerCase() })] as const),
    ...Record.fromIterableWith(['endfunction', 'endmacro'], (name) => [name, (outer: Enclosure) => ({ ...outer, definition: undefined })] as const),
};

// --- [TYPES] ---------------------------------------------------------------------------

type Enclosure = { readonly conditions: readonly (readonly string[])[]; readonly definition: string | undefined };
type Scope = { readonly folder: string; readonly binary: string; readonly project: string; readonly source: string; readonly conditions: Enclosure['conditions']; readonly active: readonly string[] };
type Unit = { readonly at: string; readonly scope: Scope; readonly commands: CMakeLists['commands'] };

// --- [MODELS] --------------------------------------------------------------------------

class CMakeLists extends Data.Class<{ readonly text: string; readonly file: string }> {
    static readonly filename = 'CMakeLists.txt';

    get #tokens() {
        const match = /(?<bracket>#?\[(?<equals>=*)\[)|(?<trivia>#[^\n\r]*|[\t\n\r ]+)|(?<quoted>"(?:\\[\s\S]|[^"\\])*")|(?<paren>[\(\)])|(?<bare>(?:\\[\s\S]|[^\t\n\r "#\(\)\\])+)/vy;
        const spans = Iterable.unfold(Number(this.text.startsWith('\uFEFF')), (at) => {
            match.lastIndex = at;
            const token = match.exec(this.text);
            const { bracket, equals, trivia, quoted, paren, bare } = token?.groups ?? {};
            const end = match.lastIndex;
            const closing = bracket === undefined ? '' : `]${equals ?? ''}]`;
            const close = closing === '' ? end : this.text.indexOf(closing, end);
            const first = bracket === undefined ? at : end + (/^\r?\n/v.exec(this.text.slice(end, end + 2))?.[0].length ?? 0);
            const start = first + Number(quoted !== undefined);
            const stop = close - Number(quoted !== undefined);
            return token === null || close < 0 ? Option.none() : Option.some([trivia !== undefined || bracket?.startsWith('#') === true ? undefined : { bare: bare !== undefined, paren, start, end: stop }, close + closing.length]);
        });
        return Array.mapAccum(Iterable.filter(spans, Predicate.isNotUndefined), 0, (level, { bare, paren, start, end }) => {
            const depth = level + Number(paren === '(') - Number(paren === ')');
            return [depth, { paren: paren !== undefined, name: bare && depth === 0 ? this.text.slice(start, end).toLowerCase() : undefined, start, end, value: this.text.slice(start, end) }] as const;
        })[1];
    }

    get commands() {
        const tokens = this.#tokens;
        const starts = tokens.flatMap(({ name, start }, at) => (name === undefined ? [] : [{ name, start, at }]));
        const stated = starts.map(({ name, start, at }, index) => ({ name, start, stated: tokens.slice(at + 2, starts[index + 1]?.at).slice(0, -1) }));
        return Array.mapAccum(
            stated,
            { conditions: [], definition: undefined },
            (outer: Enclosure, { stated: held, ...command }) =>
                [
                    ENCLOSING[command.name]?.(
                        outer,
                        held.map(({ value }) => value),
                    ) ?? outer,
                    { ...command, ...outer, words: held.filter(({ paren }) => !paren) },
                ] as const,
        )[1];
    }

    get version() {
        return Option.fromUndefinedOr(Array.dropWhile(this.commands.find(({ name }) => name === 'project')?.words ?? [], ({ value }) => value !== 'VERSION')[1]);
    }

    static locate(word: string, folder: string) {
        return word.startsWith(`${ROOT}/`) ? posix.normalize(word.slice(ROOT.length + 1)) : posix.join(folder, word);
    }

    static supports(platform: string, condition: readonly string[]) {
        return condition.some((word) => LOOSENING.has(word)) || condition.every((word, index) => SYSTEMS[word]?.some((system) => system === platform) !== NEGATING.has(condition[index - 1] ?? ''));
    }

    static read(workspaceRoot: string, tree: string) {
        const read = UndefinedOr.liftThrowable((file: string) => new CMakeLists({ text: readFileSync(join(workspaceRoot, file), 'utf-8'), file }).commands);
        const resolve = (word: string, at: string, { folder, project, source }: Scope) => {
            const folders = { CMAKE_SOURCE_DIR: tree, PROJECT_SOURCE_DIR: source, CMAKE_CURRENT_SOURCE_DIR: folder, CMAKE_CURRENT_LIST_DIR: at, CMAKE_CURRENT_FUNCTION_LIST_DIR: at };
            const values: Record.ReadonlyRecord<string, string> = { PROJECT_NAME: project, ...Record.map(folders, (held) => posix.join(ROOT, held)) };
            return word.replaceAll(/\$\{(?<name>\w+)\}/gv, (reference, name: string) => values[name] ?? reference);
        };
        const lists = posix.join(tree, CMakeLists.filename);
        const top: Scope = { folder: tree, binary: '.', project: '', source: tree, conditions: [], active: [] };
        const naming = (variable: string) =>
            (read(lists) ?? []).flatMap(({ words }) =>
                Array.dropWhile(words, ({ value }) => value !== variable)
                    .slice(1)
                    .map(({ value }) => CMakeLists.locate(resolve(value, tree, top), tree)),
            );
        const modulePath = naming('CMAKE_MODULE_PATH');
        const follow = (file: string, outer: Scope): readonly (Unit & { readonly file: string; readonly stated: readonly string[] })[] => {
            const commands = outer.active.includes(file) ? undefined : read(file);
            const at = posix.dirname(file);
            const stated = file === posix.join(outer.folder, CMakeLists.filename) ? (commands ?? []).filter(({ name }) => name === 'project').flatMap(({ words }) => words.map(({ value }) => value)) : [];
            const [name] = stated;
            const scope = { ...outer, ...(name !== undefined && { project: name.includes('$') ? posix.basename(outer.folder) : name, source: outer.folder }), active: [...outer.active, file] };
            const reached: Record.ReadonlyRecord<string, (from: string, inside: Scope, options: readonly string[]) => ReturnType<typeof follow>> = {
                include: (from, inside) => (posix.extname(from) === '' ? modulePath.map((folder) => posix.join(folder, `${from}.cmake`)) : [CMakeLists.locate(from, scope.folder)]).flatMap((module) => follow(module, inside)),
                add_subdirectory: (from, inside, options) => {
                    const located = CMakeLists.locate(from, scope.folder);
                    const folders = located.includes('$') ? globSync(posix.join(located.replaceAll(/\$\{[^\}]*\}/gv, '*'), CMakeLists.filename), { cwd: workspaceRoot }).map((each) => posix.dirname(NxWorkspace.relativize(workspaceRoot, join(workspaceRoot, each)))) : [located];
                    return folders.flatMap((folder) => follow(posix.join(folder, CMakeLists.filename), { ...inside, folder, binary: posix.join(scope.binary, options.find((word) => word !== 'EXCLUDE_FROM_ALL' && word !== 'SYSTEM') ?? posix.relative(scope.folder, folder)) }));
                },
            };
            return commands === undefined
                ? []
                : [
                      { file, at, scope, commands, stated },
                      ...commands.flatMap(({ name: command, words, conditions, definition }) => {
                          const [from = '', ...options] = words.map(({ value }) => resolve(value, at, scope));
                          return definition === undefined ? (reached[command]?.(from, { ...scope, conditions: [...scope.conditions, ...conditions] }, options) ?? []) : [];
                      }),
                  ];
        };
        const units = follow(lists, top);
        const shared = naming('CMAKE_PROJECT_INCLUDE').flatMap((file) => follow(file, top));
        const functions = new Map([...units, ...shared].flatMap(({ file, at, scope, commands }) => Record.toEntries(Array.groupBy(commands, ({ definition = '' }) => definition)).flatMap(([name, body]) => (name === '' ? [] : [[name, { file, at, scope, commands: body }] as const]))));
        const perform = ({ at, scope, commands }: Unit, active: readonly string[] = []): readonly { readonly name: string; readonly words: readonly string[]; readonly folder: string; readonly conditions: Enclosure['conditions'] }[] =>
            commands.flatMap(({ name, words: stated, conditions }) => {
                const words = stated.map(({ value }) => resolve(value, at, scope));
                const called = (name === 'cmake_language' ? words[words.indexOf('CALL') + 1] : name)?.toLowerCase() ?? '';
                const body = active.includes(called) ? undefined : functions.get(called);
                const enclosed = [...scope.conditions, ...conditions];
                return [{ name, words, folder: scope.folder, conditions: enclosed }, ...(body === undefined ? [] : perform({ ...body, scope: { ...scope, conditions: enclosed } }, [...active, called]))];
            });
        const calls = (held: typeof units) => held.flatMap((unit) => perform({ ...unit, commands: unit.commands.filter(({ definition }) => definition === undefined) }));
        const members = units.filter(({ stated }) => stated.length > 0).map(({ file, stated, scope: { folder, binary, project, conditions, active } }) => ({ root: folder, binary, name: project, file, versioned: stated.includes('VERSION'), conditions, within: active.slice(0, -1).map((each) => posix.dirname(each)) }));
        return { calls: calls(units), included: calls(shared), members: Array.dedupeWith(members, (one, other) => one.root === other.root), functions: new Map([...functions].map(([name, { file }]) => [name, file] as const)), files: Array.dedupe([...units, ...shared].map(({ file }) => file)), modulePath };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeLists };
