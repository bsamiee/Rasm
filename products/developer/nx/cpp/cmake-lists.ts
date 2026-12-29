import { globSync, readFileSync, statSync } from 'node:fs';
import { join, posix } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Match, Record, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = '{workspaceRoot}';
const SYSTEMS: Record.ReadonlyRecord<string, readonly (typeof NxWorkspace.Platform.Type)[]> = { APPLE: ['darwin'], LINUX: ['linux'], UNIX: ['darwin', 'linux'], WIN32: ['win32'], linux: ['linux'], osx: ['darwin'], windows: ['win32'] };
const TOKEN = /\s+|#?\[(?<equals>=*)\[(?:\r?\n)?(?<bracket>[\s\S]*?)\]\k<equals>\]|#[^\n\r]*|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|(?<paren>[\(\)])|(?:\\[\s\S]|[^\s"#\(\)\\])+/dgvy;

// --- [TYPES] ---------------------------------------------------------------------------

type Enclosure = { readonly conditions: readonly (readonly string[])[]; readonly definition: string | undefined };
type Scope = { readonly folder: string; readonly binaryDir: string; readonly project: string; readonly source: string; readonly conditions: Enclosure['conditions']; readonly active: readonly string[] };
type Unit = { readonly file: string; readonly scope: Scope; readonly commands: CMakeLists['commands'] };

// --- [MODELS] --------------------------------------------------------------------------

class CMakeLists extends Data.Class<{ readonly text: string; readonly file: string }> {
    static readonly filename = 'CMakeLists.txt';
    static readonly presetsFile = 'CMakePresets.json';
    static readonly projectName = (commands: CMakeLists['commands']) => commands.find(({ name, definition }) => name === 'project' && definition === undefined)?.words[0]?.value;

    get commands() {
        const tokens = this.text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#') && token.trim().length > 0);
        const [, grouped] = Array.mapAccum(tokens, { depth: 0, commandStart: 0 }, ({ depth, commandStart }, { groups = {}, indices, index }) => {
            const { paren } = groups;
            const [start = index, end = index] = indices?.groups?.['bracket'] ?? indices?.groups?.['quoted'] ?? indices?.[0] ?? [];
            const next = depth === 0 && paren === undefined ? index : commandStart;
            const level = depth + Number(paren === '(') - Number(paren === ')');
            const position = { depth: level, commandStart: next };
            return [position, { commandStart: position.commandStart, paren, start, end, value: this.text.slice(start, end) }] as const;
        });
        const calls = Map.groupBy(grouped, Struct.get('commandStart')).values().filter(Array.isArrayNonEmpty);
        return Array.mapAccum(calls, { conditions: [], definition: undefined }, (outer: Enclosure, [command, ...args]) => {
            const name = command.value.toLowerCase();
            const argumentTokens = args.slice(1, -1);
            const words = argumentTokens.filter(({ paren }) => paren === undefined);
            const { conditions } = outer;
            const replace = (condition: readonly string[]) => ({ ...outer, conditions: [...conditions.slice(0, -1), condition] });
            const next = Match.value(name).pipe(
                Match.when('if', () => ({ ...outer, conditions: [...conditions, argumentTokens.map(Struct.get('value'))] })),
                Match.when('elseif', () => replace(argumentTokens.map(Struct.get('value')))),
                Match.when('else', () => {
                    const last = conditions.at(-1) ?? [];
                    const negated = last[0] === 'NOT';
                    const symbol = negated ? last.slice(1) : last;
                    return replace(symbol.length === 1 ? [...(negated ? [] : ['NOT']), ...symbol] : []);
                }),
                Match.when('endif', () => ({ ...outer, conditions: conditions.slice(0, -1) })),
                Match.whenOr('function', 'macro', () => ({ ...outer, definition: words[0]?.value.toLowerCase() })),
                Match.whenOr('endfunction', 'endmacro', () => ({ ...outer, definition: undefined })),
                Match.orElse(() => outer),
            );
            return [next, { ...outer, name, words }] as const;
        })[1];
    }

    get version() {
        const projects = this.commands.filter(({ name, definition }) => name === 'project' && definition === undefined);
        return Array.findFirst(projects, ({ words }) => Array.findFirst(words, (_, index) => words[index - 1]?.value === 'VERSION'));
    }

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
        const expand = (listFolder: string, { folder, project, source }: Scope, paths: Record.ReadonlyRecord<string, string> = {}) => {
            const folders = { CMAKE_SOURCE_DIR: tree, PROJECT_SOURCE_DIR: source, CMAKE_CURRENT_SOURCE_DIR: folder, CMAKE_CURRENT_LIST_DIR: listFolder, CMAKE_CURRENT_FUNCTION_LIST_DIR: listFolder };
            const values: Record.ReadonlyRecord<string, string> = { PROJECT_NAME: project, ...Record.map(folders, (path) => `${ROOT}/${path}`) };
            return ({ value }: { readonly value: string }) => value.replaceAll(/\$\{(?<name>\w+)\}/gv, (reference, name: string) => values[name] ?? paths[name] ?? reference);
        };
        const top: Scope = { folder: tree, binaryDir: '.', project: '', source: tree, conditions: [], active: [] };
        const root = expand(tree, top);
        const pathsOf = (variable: string) =>
            (read(lists) ?? []).flatMap(({ words }) => {
                const [, ...paths] = Array.dropWhile(words, ({ value }) => value !== variable);
                return paths.map((word) => CMakeLists.resolveFolder(root(word), tree));
            });
        const modulePath = pathsOf('CMAKE_MODULE_PATH');
        const follow = (file: string, outer: Scope): readonly (Unit & { readonly member: boolean })[] => {
            const commands = outer.active.includes(file) ? undefined : read(file);
            const name = file === posix.join(outer.folder, CMakeLists.filename) && commands !== undefined ? CMakeLists.projectName(commands) : undefined;
            const scope = { ...outer, ...(name !== undefined && { project: name.includes('$') ? posix.basename(outer.folder) : name, source: outer.folder }), active: [...outer.active, file] };
            const local = expand(posix.dirname(file), scope);
            const traverse: Record.ReadonlyRecord<string, (words: readonly string[], inside: Scope) => ReturnType<typeof follow>> = {
                include: ([from = ''], inside) => (posix.extname(from) === '' ? modulePath.map((folder) => posix.join(folder, `${from}.cmake`)) : [CMakeLists.resolveFolder(from, scope.folder)]).flatMap((module) => follow(module, inside)),
                add_subdirectory: ([from = '', ...options], inside) => {
                    const subdirectory = CMakeLists.resolveFolder(from, scope.folder);
                    const folders = subdirectory.includes('$') ? globSync(posix.join(subdirectory.replaceAll(/\$\{[^\}]*\}/gv, '*'), CMakeLists.filename), { cwd: workspaceRoot }).map((each) => posix.dirname(NxWorkspace.relativize(workspaceRoot, join(workspaceRoot, each)))) : [subdirectory];
                    return folders.flatMap((folder) => follow(posix.join(folder, CMakeLists.filename), { ...inside, folder, binaryDir: posix.join(scope.binaryDir, options.find((word) => word !== 'EXCLUDE_FROM_ALL' && word !== 'SYSTEM') ?? posix.relative(scope.folder, folder)) }));
                },
            };
            const nested = (commands ?? []).flatMap(({ name: command, words, conditions, definition }) => {
                const visit = definition === undefined ? traverse[command] : undefined;
                const inside = { ...scope, conditions: [...scope.conditions, ...conditions] };
                return visit?.(words.map(local), inside) ?? [];
            });
            return commands === undefined ? [] : [{ file, scope, commands, member: name !== undefined }, ...nested];
        };
        const units = follow(lists, top);
        const shared = pathsOf('CMAKE_PROJECT_INCLUDE').flatMap((file) => follow(file, top));
        const reached = [...units, ...shared];
        const functions = new Map(
            reached.flatMap(({ file, commands }) => {
                const groups = Map.groupBy(commands, Struct.get('definition'));
                const parameters = Record.fromEntries(commands.filter(({ name }) => name === 'function' || name === 'macro').map(({ words: [declared, ...rest] }) => [declared?.value.toLowerCase() ?? '', rest.map(Struct.get('value'))]));
                return [...groups].flatMap(([name, body]) => (name === undefined ? [] : [[name, { file, commands: body, parameters: parameters[name] ?? [] }] as const]));
            }),
        );
        const perform = (
            { file, scope, commands }: Unit,
            active: readonly string[] = [],
            inherited: Record.ReadonlyRecord<string, string> = {},
        ): readonly { readonly file: string; readonly name: string; readonly words: readonly string[]; readonly folder: string; readonly conditions: Enclosure['conditions']; readonly callers: readonly string[] }[] => {
            const [, calls] = Array.mapAccum(commands, inherited, (paths, { name, words: args, conditions }) => {
                const words = args.map(expand(posix.dirname(file), scope, paths));
                const [key = '', value = ''] = words;
                const remaining = (name === 'set' || name === 'unset') && Record.has(paths, key) ? Record.remove(paths, key) : paths;
                const next = name === 'set' && words.length === 2 && conditions.length === 0 && value.startsWith(ROOT) ? { ...paths, [key]: value } : remaining;
                const [called = '', ...given] = name === 'cmake_language' ? words.slice(words.indexOf('CALL') + 1) : [name, ...words];
                const command = called.toLowerCase();
                const body = active.includes(command) ? undefined : functions.get(command);
                const enclosed = [...scope.conditions, ...conditions];
                const nested = body === undefined ? [] : perform({ ...body, scope: { ...scope, conditions: enclosed } }, [...active, command], { ...paths, ...Record.fromEntries(Array.zip(body.parameters, given)) });
                return [next, [{ file, name, words, folder: scope.folder, conditions: enclosed, callers: active }, ...nested]] as const;
            });
            return calls.flat();
        };
        const calls = (visitedUnits: typeof units) => visitedUnits.flatMap((unit) => perform({ ...unit, commands: unit.commands.filter(({ definition }) => definition === undefined) }));
        const members = units.filter(Struct.get('member')).map(({ file, scope: { folder, binaryDir, project, conditions, active } }) => ({ root: folder, binaryDir, name: project, file, conditions, enclosingRoots: active.slice(0, -1).map((each) => posix.dirname(each)) }));
        return { calls: calls(units), projectIncludeCalls: calls(shared), members: Array.dedupeWith(members, (one, other) => one.root === other.root), functions, files: Array.dedupe(reached.map(Struct.get('file'))), shared: reached.filter(({ scope }) => scope.folder === tree).map(Struct.get('file')), modulePath };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeLists };
