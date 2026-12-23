import { posix } from 'node:path';
import { Array, Data, Iterable, Option, Predicate, type Record, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const OPENING = new Set(['function', 'macro']);
const CLOSING = new Set(['endfunction', 'endmacro']);

// --- [TYPES] ---------------------------------------------------------------------------

type Values = ReadonlyMap<string, readonly string[]>;
type Command = CMakeLists['commands'][number];
type Scope = { readonly folder: string; readonly binary: string; readonly lists: CMakeLists; readonly active: readonly string[] };
type State = {
    readonly values: Values;
    readonly functions: ReadonlyMap<string, { readonly file: string; readonly parameters: readonly string[]; readonly body: readonly Command[] }>;
    readonly calls: readonly { readonly name: string; readonly words: readonly string[]; readonly folder: string }[];
    readonly members: readonly { readonly root: string; readonly binary: string; readonly name: string; readonly lists: CMakeLists; readonly within: readonly string[] }[];
    readonly files: readonly string[];
};

// --- [MODELS] --------------------------------------------------------------------------

class CMakeLists extends Data.Class<{ readonly text: string; readonly file: string }> {
    static readonly filename = 'CMakeLists.txt';
    static readonly #root = '{workspaceRoot}';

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
            return [depth, { depth, paren: paren !== undefined, name: bare && depth === 0 ? this.text.slice(start, end).toLowerCase() : undefined, start, end }] as const;
        })[1];
    }

    get commands() {
        const tokens = this.#tokens;
        const starts = tokens.flatMap(({ name, start }, at) => (name === undefined ? [] : [{ name, start, at }]));
        return starts.map(({ name, start, at }, index) => ({ name, start, words: tokens.slice(at + 1, starts[index + 1]?.at).flatMap(({ paren, start: from, end }) => (paren ? [] : [{ start: from, end, value: this.text.slice(from, end) }])) }));
    }

    get version() {
        return Option.fromUndefinedOr(Array.dropWhile(this.commands.find(({ name }) => name === 'project')?.words ?? [], ({ value }) => value !== 'VERSION')[1]);
    }

    get gate() {
        const project = this.commands.find(({ name }) => name === 'project');
        return this.text
            .slice(0, project?.start)
            .replaceAll(/#[^\n\r]*/gv, '')
            .trim();
    }

    static locate(word: string, folder: string) {
        return word.startsWith(`${CMakeLists.#root}/`) ? posix.normalize(word.slice(CMakeLists.#root.length + 1)) : posix.join(folder, word);
    }

    static #expand(word: string, values: Values): readonly string[] {
        return Array.reduce<string, readonly string[]>(word.split(/(?<reference>\$\{[^$\{\}]+\})/v), [''], (texts, part) => Array.cartesianWith(texts, part.startsWith('${') ? (values.get(part.slice(2, -1)) ?? [part]) : [part], (text, value) => text + value));
    }

    static read(tree: string, open: (file: string) => string | undefined) {
        const within = (folder: string) => [posix.join(CMakeLists.#root, folder)];
        const bind = (values: Values, bound: readonly (readonly [string, readonly string[]])[]): Values => new Map([...values, ...bound]);
        const add = (values: Values, name: string, held: readonly string[]) => bind(values, [[name, Array.dedupe([...(values.get(name) ?? []), ...held])]]);
        const visit = (state: State, file: string, scope: Scope): State => {
            const text = scope.active.includes(file) ? undefined : open(file);
            const lists = new CMakeLists({ text: text ?? '', file });
            const [, placed] = Array.mapAccum(lists.commands, Option.none<string>(), (outer, command) => {
                const inside = OPENING.has(command.name) ? Option.fromUndefinedOr(command.words[0]?.value.toLowerCase()) : outer;
                return [CLOSING.has(command.name) ? Option.none() : inside, { command, inside }];
            });
            const functions = placed.flatMap(({ command, inside }) =>
                OPENING.has(command.name)
                    ? Option.toArray(inside).map((name) => [name, { file, parameters: command.words.slice(1).map(({ value }) => value), body: placed.flatMap((each) => (Option.contains(each.inside, name) && !OPENING.has(each.command.name) && !CLOSING.has(each.command.name) ? [each.command] : [])) }] as const)
                    : [],
            );
            const read = run(
                { ...state, functions: new Map([...state.functions, ...functions]), files: text === undefined ? state.files : [...state.files, file], values: bind(state.values, [['CMAKE_CURRENT_LIST_DIR', within(posix.dirname(file))]]) },
                placed.flatMap(({ command, inside }) => (Option.isNone(inside) ? [command] : [])),
                { ...scope, lists, active: [...scope.active, file] },
            );
            return { ...read, values: bind(read.values, [['CMAKE_CURRENT_LIST_DIR', state.values.get('CMAKE_CURRENT_LIST_DIR') ?? []]]) };
        };
        const effects: Record.ReadonlyRecord<string, (state: State, words: readonly string[], scope: Scope, stated: readonly string[]) => State> = {
            set: (state, [name = '', ...held]) => ({
                ...state,
                values: add(
                    state.values,
                    name,
                    Array.takeWhile(held, (word) => word !== 'CACHE' && word !== 'PARENT_SCOPE'),
                ),
            }),
            list: (state, [operation, name = '', ...held]) => (operation === 'APPEND' || operation === 'PREPEND' ? { ...state, values: add(state.values, name, held) } : state),
            foreach: (state, [name = '', ...held]) => {
                const [kind, ...items] = held[0] === 'IN' ? held.slice(1) : ['ITEMS', ...held];
                return { ...state, values: add(state.values, name, kind === 'LISTS' ? items.flatMap((item) => state.values.get(item) ?? []) : items) };
            },
            project: (state, [stated = '$'], { folder, binary, lists, active }) => {
                const name = stated.includes('$') ? posix.basename(folder) : stated;
                const added = lists.file === posix.join(folder, CMakeLists.filename) && !state.members.some(({ root }) => root === folder);
                return {
                    ...state,
                    members: added ? [...state.members, { root: folder, binary, name, lists, within: active.filter((file) => file !== lists.file).map((file) => posix.dirname(file)) }] : state.members,
                    values: bind(state.values, [
                        ['PROJECT_NAME', [name]],
                        ['PROJECT_SOURCE_DIR', within(folder)],
                    ]),
                };
            },
            include: (state, [module = ''], scope) => Array.reduce(posix.extname(module) === '' ? (state.values.get('CMAKE_MODULE_PATH') ?? []).map((folder) => `${folder}/${module}.cmake`) : [module], state, (held, file) => visit(held, CMakeLists.locate(file, scope.folder), scope)),
            add_subdirectory: (state, _words, scope, [from = '', ...options]) =>
                Array.reduce(
                    CMakeLists.#expand(from, state.values).filter((source) => !source.includes('$')),
                    state,
                    (held, source) => {
                        const folder = CMakeLists.locate(source, scope.folder);
                        const into = options.find((word) => word !== 'EXCLUDE_FROM_ALL' && word !== 'SYSTEM') ?? source;
                        const child = visit({ ...held, values: bind(held.values, [['CMAKE_CURRENT_SOURCE_DIR', within(folder)]]) }, posix.join(folder, CMakeLists.filename), { ...scope, folder, binary: posix.join(scope.binary, into) });
                        return { ...child, values: held.values };
                    },
                ),
        };
        const run = (initial: State, commands: readonly Command[], scope: Scope): State =>
            Array.reduce(commands, initial, (held, command) => {
                const stated = command.words.map(({ value }) => value);
                const words = stated.flatMap((word) => CMakeLists.#expand(word, held.values));
                const [name = '', ...passed] = command.name === 'cmake_language' ? words.slice(words.indexOf('CALL') + 1) : [command.name, ...words];
                const called = name.toLowerCase();
                const definition = scope.active.includes(called) ? undefined : held.functions.get(called);
                const state = { ...held, calls: [...held.calls, { name: command.name, words, folder: scope.folder }] };
                const values =
                    definition === undefined
                        ? []
                        : [...definition.parameters.map((parameter, index) => [parameter, passed.slice(index, index + 1)] as const), ['ARGN', passed.slice(definition.parameters.length)] as const, ['ARGV', passed] as const, ['CMAKE_CURRENT_FUNCTION_LIST_DIR', within(posix.dirname(definition.file))] as const];
                return definition === undefined ? (effects[command.name]?.(state, words, scope, stated) ?? state) : { ...run({ ...state, values: bind(state.values, values) }, definition.body, { ...scope, active: [...scope.active, called] }), values: state.values };
            });
        const file = posix.join(tree, CMakeLists.filename);
        const top = { folder: tree, binary: '.', active: [], lists: new CMakeLists({ text: '', file }) };
        const values = new Map(['CMAKE_SOURCE_DIR', 'CMAKE_CURRENT_SOURCE_DIR', 'PROJECT_SOURCE_DIR'].map((name) => [name, within(tree)] as const));
        const stated = visit({ values, functions: new Map(), calls: [], members: [], files: [] }, file, top);
        const folders = (name: string) => (stated.values.get(name) ?? []).map((folder) => CMakeLists.locate(folder, tree));
        const included = Array.reduce<string, State>(folders('CMAKE_PROJECT_INCLUDE'), { ...stated, calls: [] }, (state, module) => visit(state, module, top));
        return { ...Struct.pick(stated, ['calls', 'members']), functions: new Map([...included.functions].map(([name, definition]) => [name, definition.file] as const)), files: Array.dedupe(included.files), modulePath: folders('CMAKE_MODULE_PATH'), included: included.calls };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeLists };
