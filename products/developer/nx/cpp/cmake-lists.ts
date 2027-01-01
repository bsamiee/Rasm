import { globSync, readFileSync, statSync } from 'node:fs';
import { join, posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Match, Record, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = '{workspaceRoot}';
const SYSTEMS: Record.ReadonlyRecord<string, readonly (typeof NxWorkspace.Platform.Type)[]> = { APPLE: ['darwin'], LINUX: ['linux'], UNIX: ['darwin', 'linux'], WIN32: ['win32'], linux: ['linux'], osx: ['darwin'], windows: ['win32'] };
const TOKEN = /\s+|#?\[(?<equals>=*)\[(?:\r?\n)?(?<bracket>[\s\S]*?)\]\k<equals>\]|#[^\n\r]*|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|(?<paren>[\(\)])|(?:\\[\s\S]|[^\s"#\(\)\\])+/dgvy;

// --- [TYPES] ---------------------------------------------------------------------------

type Conditions = readonly (readonly string[])[];
type Scope = { readonly folder: string; readonly binaryDir: string; readonly project: string; readonly source: string; readonly conditions: Conditions; readonly active: readonly string[]; readonly paths: Record.ReadonlyRecord<string, string> };
type Unit = { readonly file: string; readonly scope: Scope; readonly member: boolean; readonly calls: readonly { readonly name: string; readonly words: readonly string[]; readonly scope: Scope }[] };

class CMakeLists extends Data.Class<{ readonly text: string; readonly file: string }> {
    static readonly filename = 'CMakeLists.txt';
    static readonly presetsFile = 'CMakePresets.json';

    get commands() {
        const tokens = this.text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#') && token.trim().length > 0);
        const [, grouped] = Array.mapAccum(tokens, { depth: 0, commandStart: 0 }, ({ depth, commandStart }, { groups = {}, indices, index }) => {
            const { paren } = groups;
            const [start = index, end = index] = indices?.groups?.['bracket'] ?? indices?.groups?.['quoted'] ?? indices?.[0] ?? [];
            const position = { depth: depth + Number(paren === '(') - Number(paren === ')'), commandStart: depth === 0 && paren === undefined ? index : commandStart };
            return [position, { commandStart: position.commandStart, paren, start, end, value: this.text.slice(start, end) }] as const;
        });
        const calls = Map.groupBy(grouped, Struct.get('commandStart')).values().filter(Array.isArrayNonEmpty);
        return Array.mapAccum(calls, { frames: [], definition: undefined }, (outer: { readonly frames: readonly Conditions[]; readonly definition: string | undefined }, [command, ...args]) => {
            const name = command.value.toLowerCase();
            const argumentTokens = args.slice(1, -1);
            const words = argumentTokens.filter(({ paren }) => paren === undefined);
            const { frames } = outer;
            const branch = () => {
                const [active = [], ...prior] = frames.at(-1) ?? [];
                const negated = active[0] === 'NOT';
                const symbol = negated ? active.slice(1) : active;
                const excluded = symbol.length === 1 ? [[...(negated ? [] : ['NOT']), ...symbol]] : [];
                return { ...outer, frames: [...frames.slice(0, -1), [name === 'else' ? [] : argumentTokens.map(Struct.get('value')), ...excluded, ...prior]] };
            };
            const next = Match.value(name).pipe(
                Match.when('if', () => ({ ...outer, frames: [...frames, [argumentTokens.map(Struct.get('value'))]] })),
                Match.whenOr('elseif', 'else', branch),
                Match.when('endif', () => ({ ...outer, frames: frames.slice(0, -1) })),
                Match.whenOr('function', 'macro', () => ({ ...outer, definition: words[0]?.value.toLowerCase() })),
                Match.whenOr('endfunction', 'endmacro', () => ({ ...outer, definition: undefined })),
                Match.orElse(() => outer),
            );
            return [next, { conditions: frames.flat().filter(Array.isReadonlyArrayNonEmpty), definition: outer.definition, name, words }] as const;
        })[1];
    }

    sources(roots: ReadonlyMap<string, string>) {
        const commands = this.commands.filter(({ definition }) => definition === undefined);
        const argument = ({ start, end, value }: CMakeLists['commands'][number]['words'][number]) => {
            const bracket = this.text[end] === ']';
            const keyword = bracket || this.text[start - 1] === '"' ? '' : value;
            const [head = ''] = value.split('/', 1);
            const root = bracket ? undefined : roots.get(head);
            const rest = root === undefined ? value : value.slice(head.length);
            const literal = bracket ? value : (root ?? '') + rest.replaceAll(/\\\r?\n/gv, '').replaceAll(/\\(?<character>[\s\S])/gv, '$<character>');
            const expansion = !bracket && /(?<!\\)\$(?:<|(?:CACHE|ENV)?\{)/v.test(rest);
            return { keyword, path: literal === '' || expansion ? undefined : literal };
        };
        const recursive = commands.filter(({ name, words }) => name === 'file' && words[0]?.value === 'GLOB_RECURSE').flatMap(({ words }) => words.slice(2).flatMap((word, index) => (words[index + 1]?.value === 'RELATIVE' ? [] : Array.fromNullishOr(argument(word).path))));
        const sets = commands
            .filter(({ name }) => name === 'target_sources')
            .flatMap(({ words }) => {
                const args = words.slice(1).map(argument);
                return Array.mapAccum(args, { exported: false, section: '', headers: false }, (state: { readonly exported: boolean; readonly section: string; readonly headers: boolean }, { keyword, path }, index) => {
                    const next = Match.value(keyword).pipe(
                        Match.whenOr('PRIVATE', 'PUBLIC', 'INTERFACE', (scope) => ({ exported: scope !== 'PRIVATE', section: '', headers: false })),
                        Match.when('FILE_SET', () => ({ ...state, section: keyword, headers: args[index + 1]?.path === 'HEADERS' || (args[index + 2]?.keyword === 'TYPE' && args[index + 3]?.path === 'HEADERS') })),
                        Match.whenOr('TYPE', 'BASE_DIRS', 'FILES', () => (state.section === '' ? state : { ...state, section: keyword })),
                        Match.orElse(() => state),
                    );
                    const member = next === state ? path : undefined;
                    return [next, { file: state.section === 'FILES' ? member : undefined, base: state.exported && state.headers && state.section === 'BASE_DIRS' ? member : undefined }] as const;
                })[1];
            });
        return { recursive, files: Array.flatMapNullishOr(sets, Struct.get('file')), bases: Array.flatMapNullishOr(sets, Struct.get('base')) };
    }

    get version() {
        const projects = this.commands.filter(({ name, definition }) => name === 'project' && definition === undefined);
        return Array.findFirst(projects, ({ words }) => Array.findFirst(words, (_, index) => words[index - 1]?.value === 'VERSION'));
    }

    static readonly projectName = (commands: CMakeLists['commands']) => commands.find(({ name, definition }) => name === 'project' && definition === undefined)?.words[0]?.value;

    static resolveFolder(word: string, folder: string) {
        return word.startsWith(`${ROOT}/`) ? posix.normalize(word.slice(ROOT.length + 1)) : posix.join(folder, word);
    }

    static supports(platform: string, condition: readonly string[]) {
        return condition.some((word) => ['OR', '|', ',', '('].includes(word)) || condition.every((word, index) => SYSTEMS[word]?.some((system) => system === platform) !== ['NOT', 'not', '!'].includes(condition[index - 1] ?? ''));
    }

    static read(workspaceRoot: string, lists: string) {
        const tree = posix.dirname(lists);
        const parsed = new Map<string, CMakeLists['commands'] | undefined>();
        const read = (file: string) =>
            parsed.getOrInsertComputed(file, () => {
                const path = join(workspaceRoot, file);
                return statSync(path, { throwIfNoEntry: false })?.isFile() === true ? new CMakeLists({ text: readFileSync(path, 'utf-8'), file }).commands : undefined;
            });
        const top: Scope = { folder: tree, binaryDir: '.', project: '', source: tree, conditions: [], active: [], paths: {} };
        const evaluate = (file: string, scope: Scope, commands: CMakeLists['commands'], visit?: (call: Unit['calls'][number]) => { readonly paths: Scope['paths']; readonly units: readonly Unit[] } | undefined) => {
            const listFolder = posix.dirname(file);
            const folders = { CMAKE_SOURCE_DIR: tree, PROJECT_SOURCE_DIR: scope.source, CMAKE_CURRENT_SOURCE_DIR: scope.folder, CMAKE_CURRENT_LIST_DIR: listFolder, CMAKE_CURRENT_FUNCTION_LIST_DIR: listFolder };
            const values: Scope['paths'] = { PROJECT_NAME: scope.project, ...Record.map(folders, (path) => `${ROOT}/${path}`) };
            const [paths, steps] = Array.mapAccum(commands, scope.paths, (current, { name, words: args, conditions }) => {
                const words = args.map(({ value }) => value.replaceAll(/\$\{(?<name>\w+)\}/gv, (reference, key: string) => values[key] ?? current[key] ?? reference));
                const call = { name, words, scope: { ...scope, paths: current, conditions: [...scope.conditions, ...conditions] } };
                const nested = visit?.(call);
                const [key = '', value = ''] = words;
                const remaining = (name === 'set' || name === 'unset') && Record.has(current, key) ? Record.remove(current, key) : current;
                const next = name === 'set' && words.length === 2 && conditions.length === 0 && value.startsWith(ROOT) ? { ...current, [key]: value } : remaining;
                return [nested?.paths ?? next, { call, units: nested?.units ?? [] }] as const;
            });
            return { paths, calls: steps.map(Struct.get('call')), units: steps.flatMap(Struct.get('units')) };
        };
        const statements = (commands: CMakeLists['commands']) => commands.filter(({ definition }) => definition === undefined);
        const settings = evaluate(
            lists,
            top,
            statements(read(lists) ?? []).filter(({ name }) => name === 'set' || name === 'unset' || name === 'list'),
        );
        const pathsOf = (variable: string) =>
            settings.calls.flatMap(({ name, words }) => {
                const [key, ...entries] = name === 'list' ? words.slice(1) : words;
                return key === variable ? entries.map((word) => CMakeLists.resolveFolder(word, tree)) : [];
            });
        const modulePath = pathsOf('CMAKE_MODULE_PATH');
        const follow = (file: string, outer: Scope): { readonly paths: Scope['paths']; readonly units: readonly Unit[] } => {
            const commands = outer.active.includes(file) ? undefined : read(file);
            const project = file === posix.join(outer.folder, CMakeLists.filename) && commands !== undefined ? CMakeLists.projectName(commands) : undefined;
            const scope = { ...outer, ...(project !== undefined && { project: project.includes('$') ? posix.basename(outer.folder) : project, source: outer.folder }), active: [...outer.active, file] };
            const traverse: Record.ReadonlyRecord<string, (words: readonly string[], inside: Scope) => ReturnType<typeof follow> | undefined> = {
                include: ([from = ''], inside) => {
                    const module = posix.extname(from) === '' ? modulePath.map((folder) => posix.join(folder, `${from}.cmake`)).find((candidate) => read(candidate) !== undefined) : CMakeLists.resolveFolder(from, scope.folder);
                    return module === undefined ? undefined : follow(module, inside);
                },
                add_subdirectory: ([from = '', ...options], inside) => {
                    const subdirectory = CMakeLists.resolveFolder(from, scope.folder);
                    const folders = subdirectory.includes('$') ? globSync(posix.join(subdirectory.replaceAll(/\$\{[^\}]*\}/gv, '*'), CMakeLists.filename), { cwd: workspaceRoot }).map((each) => posix.dirname(NxWorkspace.relativize(workspaceRoot, join(workspaceRoot, each)))) : [subdirectory];
                    const binary = options.find((word) => word !== 'EXCLUDE_FROM_ALL' && word !== 'SYSTEM');
                    return { paths: inside.paths, units: folders.flatMap((folder) => follow(posix.join(folder, CMakeLists.filename), { ...inside, folder, binaryDir: posix.join(scope.binaryDir, binary ?? posix.relative(scope.folder, folder)) }).units) };
                },
            };
            const { paths, calls, units } = evaluate(file, scope, statements(commands ?? []), (call) => traverse[call.name]?.(call.words, call.scope));
            return { paths, units: commands === undefined ? [] : [{ file, scope, calls, member: project !== undefined }, ...units] };
        };
        const { paths, units } = follow(lists, top);
        const shared = pathsOf('CMAKE_PROJECT_INCLUDE').flatMap((file) => follow(file, { ...top, paths }).units);
        const reached = [...units, ...shared];
        const functions = new Map(
            [...parsed].flatMap(([file, commands = []]) => {
                const groups = Map.groupBy(commands, Struct.get('definition'));
                return statements(commands).flatMap(({ name, words: [declared, ...rest] }) => {
                    const key = declared?.value.toLowerCase();
                    return (name === 'function' || name === 'macro') && key !== undefined ? [[key, { file, commands: groups.get(key) ?? [], parameters: rest.map(Struct.get('value')) }] as const] : [];
                });
            }),
        );
        const perform = (file: string, calls: Unit['calls'], callers: readonly string[] = []): readonly { readonly file: string; readonly name: string; readonly words: readonly string[]; readonly folder: string; readonly conditions: Conditions; readonly callers: readonly string[] }[] =>
            calls.flatMap(({ name, words, scope }) => {
                const [called = '', ...given] = name === 'cmake_language' ? words.slice(words.indexOf('CALL') + 1) : [name, ...words];
                const command = called.toLowerCase();
                const body = callers.includes(command) ? undefined : functions.get(command);
                const nested = body === undefined ? [] : perform(body.file, evaluate(body.file, { ...scope, paths: { ...scope.paths, ...Record.fromEntries(Array.zip(body.parameters, given)) } }, body.commands).calls, [...callers, command]);
                return [{ file, name, words, folder: scope.folder, conditions: scope.conditions, callers }, ...nested];
            });
        const calls = (visited: readonly Unit[]) => visited.flatMap((unit) => perform(unit.file, unit.calls));
        const members = units.filter(Struct.get('member')).map(({ file, scope: { folder, binaryDir, project, conditions, active } }) => ({ root: folder, binaryDir, name: project, file, conditions, enclosingRoots: active.slice(0, -1).map((each) => posix.dirname(each)) }));
        return { calls: calls(units), projectIncludeCalls: calls(shared), members: Array.dedupeWith(members, (one, other) => one.root === other.root), functions, files: Array.dedupe(reached.map(Struct.get('file'))), shared: reached.filter(({ scope }) => scope.folder === tree).map(Struct.get('file')), modulePath };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeLists };
