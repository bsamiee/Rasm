import type { Call as Judged, Table, Verdict } from '@rasm/agent-policy/policy';
import { Call } from '@rasm/agent-report';
import { tasks as projectGraph } from '@rasm/nx/project-graph';
import { Shell } from '@rasm/shell';
import { type Dialect, posix } from '@rasm/shell/dialect';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Cache, Config, Effect, Equal, FileSystem, Function, Match, Option, Path, Predicate, Record, Schema, String } from 'effect';
import { CommandLine } from 'effect/process';
import type { CallExpr, Word } from 'sh-syntax';
import { covers, execute } from '#/rules/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Graph = Effect.Success<ReturnType<typeof projectGraph>> & { readonly root: string };
type Row = NonNullable<ReturnType<Graph['tasks']['get']>>;
type Steps = (typeof Hooks.Type)['steps'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAUNCHERS: ReadonlySet<string> = new Set(['', 'pnpm exec', 'npx', 'uv run', 'mise exec', 'pixi run', 'npm exec']);
const LAUNCHER_PROGRAMS: ReadonlySet<string> = new Set([...LAUNCHERS].flatMap((launcher) => launcher.split(' ').slice(0, 1).filter(String.isNonEmpty)));
const BOUNDED_PROGRAMS: ReadonlySet<string> = new Set([...LAUNCHER_PROGRAMS, 'timeout']);
const CONTAINER = /^--?(?:workspace|project)(?:=|$)/u;
const CONTAINERS = ['-workspace', '-project'];
const PLAIN_WORD = /^[\w./:@%+=,-]+$/u;
const RUN_COMMANDS_SHELL = posix('sh', {});
const finiteVerbs: ReadonlySet<string> = new Set(['sync', 'sync:check', 'conformance:check']);
const stackOperations: Readonly<Record<string, { readonly aggregate: string; readonly args: readonly string[]; readonly applies: boolean }>> = {
    up: { aggregate: 'deploy', args: [], applies: true },
    preview: { aggregate: 'dry-run', args: [], applies: false },
    refresh: { aggregate: 'dry-run', args: [], applies: false },
    destroy: { aggregate: 'deploy', args: ['--operation=destroy'], applies: true },
};
const stackFlags = ['--stack', '-s', '--yes', '-y', '--skip-preview', '--non-interactive', '--cwd', '-C'];

// --- [MODELS] --------------------------------------------------------------------------

const Words = Schema.Array(Schema.String);
const Command = Schema.Struct({ command: Schema.Union([Schema.String, Schema.Struct({ argv: Words })]) }).pipe(Schema.NullOr, Schema.optionalKey);
const Hooks = Schema.fromJsonString(Schema.Struct({ steps: Schema.Record(Schema.String, Schema.Struct({ check: Command, check_diff: Command, check_list_files: Command, fix: Command })) }));
const Plan = Schema.fromJsonString(Schema.Struct({ steps: Schema.Array(Schema.Struct({ status: Schema.String, fileCount: Schema.optionalKey(Schema.Finite) })) }));
const Metadata = Schema.fromJsonString(Schema.Struct({ workspace_root: Schema.String, packages: Schema.Array(Schema.Struct({ name: Schema.String, manifest_path: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const launcherOf = (invocation: Invocation): Option.Option<readonly [Word, Word]> =>
    Option.flatMap(Option.all([invocation.node, invocation.head]), ([stmt, word]) => {
        const args = stmt.cmd?.type === 'CallExpr' ? stmt.cmd.args : [];
        return Option.all([Array.head(args), Array.get(args, args.indexOf(word) - 1)]);
    });
const extentOf = (invocation: Invocation): Option.Option<readonly [Word, Word]> =>
    !invocation.within.every((within) => within._tag === 'Wrapper' && BOUNDED_PROGRAMS.has(within.name)) || invocation.within.length === 0 ? invocation.span : Option.all([Option.map(launcherOf(invocation), ([first]) => first), Option.map(invocation.span, ([, last]) => last)]);
const isRaw = (invocation: Invocation, programs: ReadonlySet<string>) => invocation.inner.length === 0 && Option.isNone(invocation.repeated) && invocation.assigns.length === 0 && !invocation.runs('nx', 'hk') && invocation.within.every((within) => within._tag === 'Wrapper' && programs.has(within.name));
const findUp = Effect.fnUntraced(function* (cwd: string, marker: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const ancestors = Array.unfold(
        Option.some(path.resolve(cwd)),
        Option.map((folder) => [folder, Option.liftPredicate(path.dirname(folder), (parent) => parent !== folder)] as const),
    );
    return yield* Effect.findFirst(ancestors, (folder) => Effect.orElseSucceed(fs.exists(path.join(folder, marker)), () => false));
});
const readGraph = Effect.fnUntraced(function* (cwd: string) {
    const path = yield* Path.Path;
    const root = yield* Effect.fromOption(yield* findUp(cwd, 'nx.json'));
    const data = yield* Config.option(Config.String('NX_WORKSPACE_DATA_DIRECTORY'));
    const holder = yield* Option.match(data, { onNone: () => Effect.succeedNone, onSome: (folder) => findUp(path.resolve(root, folder), 'nx.json') });
    const own = yield* Effect.fromOption(Option.filter(Option.some(root), (at) => Option.match(holder, { onNone: () => true, onSome: (holding) => holding === at })));
    return { ...(yield* projectGraph(own)), root: own };
}, Effect.option);
const toolsOf = (graph: Graph, { project, target, runs }: Row, configuration: Option.Option<string>) => (runs._tag === 'Aggregate' ? [{ project, target, tools: runs.members.filter((member) => !runsNothing(graph, project, member, configuration)) }] : []);
const readGraphOf = (invocation: Invocation, isWanted: boolean) =>
    Option.match(
        Option.filter(invocation.cwd, () => isWanted),
        { onNone: () => Effect.succeedNone, onSome: readGraph },
    );
const runsNothing = (graph: Graph, project: string, target: string, configuration: Option.Option<string>): boolean => {
    const row = graph.tasks.get([project, target, ...Option.toArray(configuration)].join(':')) ?? graph.tasks.get(`${project}:${target}`);
    return Array.isArray(row?.options['runs']) && Array.isReadonlyArrayEmpty(row.options['runs']);
};
const resolveRows = (nx: Invocation, { tasks: rows }: Graph): readonly Row[] => {
    const [verb, subject] = [Option.getOrElse(nx.operand(), () => ''), Option.getOrElse(nx.operand(1), () => '')];
    const list = (flag: string) => Array.getSomes(nx.values(flag).map(({ text }) => text)).flatMap((value) => value.split(','));
    const projects = Array.match(list('-p'), { onEmpty: () => Array.dedupe(rows.values().map(({ project }) => project)), onNonEmpty: Function.identity });
    const keys = Match.value(verb).pipe(
        Match.when('run', () => [subject.split(':').slice(0, 2).join(':')]),
        Match.when(Match.is('run-many', 'affected'), () => Array.cartesianWith(projects, list('-t'), (project, target) => `${project}:${target}`)),
        Match.orElse(() => [`${subject}:${verb}`]),
    );
    return keys.flatMap((key) => Array.fromNullishOr(rows.get(key)));
};
const expandRow = (graph: Graph, row: Row): readonly Row[] => [row, ...(row.runs._tag === 'Aggregate' ? row.runs.members.flatMap((member) => Array.fromNullishOr(graph.tasks.get(`${row.project}:${member}`))).flatMap((member) => expandRow(graph, member)) : [])];
const folderOf = (graph: Graph, path: Path.Path, row: Row): string => path.join(graph.root, row.runs._tag === 'Commands' ? row.runs.cwd : Option.getOrElse(Option.liftPredicate(row.options['cwd'], Predicate.isString), () => row.root));
const collectLines = (options: unknown): readonly (readonly string[])[] =>
    Match.value(options).pipe(
        Match.when(Predicate.isString, (text) => [text.split(/\s+/u)]),
        Match.when(Schema.is(Words), (words) => [words]),
        Match.when(Predicate.isObjectOrArray, (nested) => Object.values(nested).flatMap(collectLines)),
        Match.orElse(() => []),
    );
const helpsOf = (row: Row) => {
    const help = Option.filter(
        Option.map(row.help, (command) => command.split(' ')),
        (words) => Option.isNone(row.configuration) && words.every((word) => PLAIN_WORD.test(word)),
    );
    return Option.getOrElse(help, Array.empty<string>).flatMap((program, at, words) => {
        const named = words.slice(at + 1).filter((word) => !word.startsWith('-'));
        return LAUNCHERS.has(words.slice(0, at).join(' ')) ? [{ row, program, named, stated: named.join(' ') }] : [];
    });
};
const listHelps = Function.memoize((rows: Graph['tasks']) => Array.fromIterable(rows.values()).flatMap(helpsOf));
const readWords = Effect.runSync(
    Cache.makeWith(
        Effect.fnUntraced(function* (line: string) {
            const script = yield* Shell.use((shell) => shell.read(line, { dialect: RUN_COMMANDS_SHELL }));
            return script.tree.links
                .keys()
                .filter((node): node is CallExpr => node.type === 'CallExpr')
                .map(({ args }) => args.map((word) => script.expanded(word)))
                .toArray();
        }),
        { capacity: Number.POSITIVE_INFINITY, requireServicesAt: 'lookup' },
    ),
);
const readHelp = Effect.fnUntraced(function* (help: ReturnType<typeof helpsOf>[number]) {
    const { row, program, named } = help;
    const commands = row.runs._tag === 'Commands' ? (yield* Effect.forEach(row.runs.lines, (line) => Cache.get(readWords, line))).flat() : collectLines(row.options).map(Array.map(Option.some));
    const isNamed = (word: Option.Option<string>) => Option.contains(word, program) || Option.exists(Array.head(named), (first) => Option.contains(word, first));
    const found = commands.flatMap((line) => Option.toArray(Option.map(Array.findFirstIndex(line, isNamed), (index) => line.slice(Option.contains(line[index] ?? Option.none(), program) ? index + 1 : index))));
    const lines = Array.isReadonlyArrayEmpty(found) ? [new Set<string>()] : found.flatMap((line) => Option.toArray(Option.map(Option.all(line), (words) => new Set(words))));
    return { ...help, lines, configured: lines.reduce((all, line) => all.union(line), new Set<string>()) };
});
const locate = Effect.fnUntraced(function* (words: Invocation['words'], cwd: string, root: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    return yield* Effect.forEach(
        words,
        Effect.fnUntraced(function* (word) {
            const inside = Option.filter(
                Option.map(word.text, (text) => path.resolve(cwd, text)),
                (file) => covers(path, root, file),
            );
            const exists = yield* Option.match(inside, { onNone: () => Effect.succeed(false), onSome: (file) => Effect.orElseSucceed(fs.exists(file), () => false) });
            return { word, file: Option.filter(inside, () => exists) };
        }),
    );
});
const restate = (graph: Graph, picks: Array.NonEmptyReadonlyArray<Row>, forwarded: readonly string[], everywhere: boolean): Array.NonEmptyReadonlyArray<string> => {
    const [first] = picks;
    const aggregate = Array.findFirst(graph.tasks.values(), ({ project, target, configuration, runs }) => (project === first.project && Option.isNone(configuration) && runs._tag === 'Aggregate' && runs.members.includes(first.target) ? Option.some({ target, members: runs.members }) : Option.none()));
    const projects = everywhere ? [] : ['-p', picks.map(({ project }) => project).join(',')];
    const forward = Array.isReadonlyArrayEmpty(forwarded) ? [] : ['--', ...forwarded];
    return picks.length > 1
        ? Array.make('nx', 'run-many', '-t', first.target, ...projects)
        : Option.match(
              Option.filter(aggregate, ({ members }) => members.length === 1 && Array.isReadonlyArrayEmpty(forwarded)),
              { onNone: () => Array.make('nx', 'run', `${first.project}:${first.target}`, ...forward), onSome: ({ target }) => Array.make('nx', target, first.project) },
          );
};
const route = Effect.fnUntraced(function* (invocation: Invocation, graph: Graph, cwd: string) {
    const path = yield* Path.Path;
    const operands = yield* locate(
        invocation.operands.map(({ word }) => word),
        cwd,
        graph.root,
    );
    const values = yield* Effect.forEach(invocation.flags, (flag) => locate(flag.values, cwd, graph.root));
    const flags = Array.zipWith(invocation.flags, values, ({ spelled, values: given }, located) => {
        const written = Option.all([spelled, ...given.filter(({ node }) => Option.isSome(node))].map(({ text }) => text));
        return { spelling: spelled.text, known: Option.isSome(written), words: Option.getOrElse(written, Array.empty<string>), paths: Array.getSomes(located.map(({ file }) => file)) };
    });
    const files = Array.getSomes(operands.map(({ file }) => file));
    const paths = [...files, ...flags.flatMap(({ paths: given }) => given)];
    const stated = [...invocation.path, ...operands.flatMap(({ word, file }) => (Option.isSome(file) ? [] : Option.toArray(word.text)))].join(' ');
    const helps = yield* Effect.forEach(
        listHelps(graph.tasks).filter((help) => invocation.runs(help.program) && help.stated === stated),
        readHelp,
    );
    const direct = Array.dedupe((Array.isReadonlyArrayEmpty(paths) ? [cwd] : paths).flatMap((at) => Option.toArray(graph.owner(at))));
    const below = Array.isReadonlyArrayEmpty(paths) && !helps.some(({ row }) => row.cached && direct.includes(row.project)) ? Array.dedupe(helps.filter(({ row }) => row.cached && covers(path, cwd, path.join(graph.root, row.root))).map(({ row }) => row.project)) : [];
    const widened = Array.isReadonlyArrayNonEmpty(below);
    const owners = widened ? below : direct;
    const peers = helps.filter(({ row }) => owners.includes(row.project));
    const asked = new Set(flags.flatMap(({ spelling }) => Option.toArray(spelling)));
    const written = new Set(flags.flatMap(({ words }) => words));
    const known = flags.every((flag) => flag.known) && operands.every(({ word }) => Option.isSome(word.text));
    const namedIn = (folder: string) => new Set([...written, ...stated.split(' '), ...files.map((file) => path.relative(folder, file) || '.')]);
    const fits = (help: (typeof peers)[number]) => {
        const others = peers.filter(({ row }) => row.project === help.row.project && row.target !== help.row.target);
        const folder = folderOf(graph, path, help.row);
        const named = namedIn(folder);
        const consumed = flags.filter(({ words }) => !words.every((word) => help.configured.has(word))).every(({ paths: given }) => given.every((file) => file === folder || file === path.join(graph.root, help.row.root) || help.configured.has(path.relative(folder, file))));
        const excluded = [...asked].some((word) => !help.configured.has(word) && others.some(({ configured }) => configured.has(word)));
        const same = help.lines.some((line) => line.isSubsetOf(named));
        const differs = flags.some(({ words, paths: given }) => Array.isReadonlyArrayEmpty(given) && Array.take(words, 1).some((word) => help.configured.has(word)) && !words.every((word) => help.configured.has(word)));
        return help.row.cached && known && consumed && !excluded && !differs && same;
    };
    const fit = peers.filter(fits);
    const rows = fit.map(({ row }) => row);
    const absorbed = Array.match(fit, { onEmpty: () => new Set<string>(), onNonEmpty: ([first, ...others]) => others.reduce((common, { configured }) => common.intersection(configured), first.configured) });
    const owned = owners.map((owner) => [owner, rows.filter(({ project }) => project === owner)] as const);
    const picks = owned.flatMap(([, own]) => (own.length === 1 ? own : []));
    const inner = files.filter((file) => !picks.some((pick) => file === path.join(graph.root, pick.root) || absorbed.has(path.relative(folderOf(graph, path, pick), file) || '.')));
    const forwarded = [...flags.flatMap(({ words, paths: given }) => (Array.isReadonlyArrayNonEmpty(given) ? [] : words)).filter((word) => !absorbed.has(word)), ...Array.take(picks, 1).flatMap((pick) => inner.map((file) => path.relative(folderOf(graph, path, pick), file) || '.'))];
    const narrowed = Array.isReadonlyArrayNonEmpty(inner) && (picks.length !== 1 || widened);
    const ready = Option.filter(
        Option.all([Option.liftPredicate(picks, Array.isArrayNonEmpty), extentOf(invocation)]),
        ([chosen]) => (widened || chosen.length === owners.length) && chosen.every(({ target }) => target === chosen[0].target) && !narrowed && ((chosen.length === 1 && !widened) || Array.isReadonlyArrayEmpty(forwarded)),
    );
    return Match.value({ several: Option.getOrUndefined(Array.findFirst(owned, ([, own]) => own.length > 1)), ready: Option.getOrUndefined(ready) }).pipe(
        Match.when({ several: Match.defined }, ({ several: [owner, own] }): readonly Verdict<'Shell'>[] => [{ subject: invocation.label, deny: `matches several targets of ${owner}`, values: { instead: `run one of: ${own.map((row) => `nx run ${row.project}:${row.target}`).join(', ')}` } }]),
        Match.when({ ready: Match.defined }, ({ ready: [chosen, span] }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.replace(span, restate(graph, chosen, forwarded, widened && cwd === graph.root))] }]),
        Match.orElse((): readonly Verdict<'Shell'>[] => []),
    );
});
const readSteps = Effect.fnUntraced(function* (root: string) {
    const path = yield* Path.Path;
    const { stdout, code } = yield* execute(root)(['pkl', 'eval', '--format', 'json', path.join(root, '.config/hk.pkl')]);
    return Option.match(
        Option.filter(Schema.decodeOption(Hooks)(stdout), () => code === 0),
        { onNone: (): Steps => ({}), onSome: ({ steps }) => steps },
    );
});
const argvOf = (mode: Steps[string]['check']): readonly string[] => (mode === null || mode === undefined || Predicate.isString(mode.command) ? [] : mode.command.argv);
const spellingsOf = (invocation: Invocation, word: string): readonly string[] =>
    Option.match(
        Array.findFirst(invocation.flags, ({ flag, spelled }) => spelled.spells(word) && flag.spells(word)),
        { onNone: () => [word], onSome: ({ flag }) => flag.spellings },
    );
const matchSteps = (steps: Steps, invocation: Invocation, asked: readonly string[]) =>
    Array.dedupeWith(
        Record.toEntries(steps).flatMap(([step, modes]) => {
            const checks = [argvOf(modes.check), argvOf(modes.check_diff), argvOf(modes.check_list_files)];
            const sides = [...checks.map((own) => ({ mode: 'check' as const, own, other: argvOf(modes.fix) })), { mode: 'fix' as const, own: argvOf(modes.fix), other: checks.flat() }];
            return sides.flatMap(({ mode, own, other }) => {
                const [program = '', ...given] = own;
                const words = given.filter((word) => word !== '{{files}}');
                const distinct = other.length === 0 ? [] : words.filter((word) => !other.includes(word));
                const isStep = (word: string) => spellingsOf(invocation, word).some((spelling) => words.includes(spelling));
                const isAsked = (word: string) => asked.some((stated) => spellingsOf(invocation, stated).includes(word));
                return invocation.runs(program) && own.includes('{{files}}') && asked.every(isStep) && distinct.every(isAsked) ? [{ step, mode }] : [];
            });
        }),
        (left, right) => left.step === right.step && left.mode === right.mode,
    );
const subcommandOf = (argv: readonly string[]) => Array.takeWhile(argv.slice(1), (word) => !word.startsWith('-') && word !== '{{files}}').join(' ');
const stepsRunning = (steps: Steps, invocation: Invocation, command: string) =>
    Record.toEntries(steps).flatMap(([step, { check, check_diff, check_list_files, fix }]) => {
        const argv = [check, check_diff, check_list_files, fix].map(argvOf).find((own) => invocation.runs(own[0] ?? '') && own.includes('{{files}}') && subcommandOf(own) === command);
        return argv === undefined ? [] : [{ step, argv, fixes: Predicate.isNotNullish(fix) }];
    });
const plansFiles = Effect.fnUntraced(function* (step: string, mode: 'check' | 'fix', files: readonly string[], cwd: string) {
    const { stdout } = yield* execute(cwd)(['hk', mode, '--step', step, '--plan', '--json', ...files]);
    return Option.exists(Schema.decodeOption(Plan)(stdout), ({ steps: planned }) => planned.some(({ status, fileCount }) => status === 'included' && fileCount === files.length));
});
const routeStep = Effect.fnUntraced(function* (invocation: Invocation, steps: Steps, root: string, cwd: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const words = yield* locate(invocation.words.slice(1), cwd, root);
    const located = Array.getSomes(words.map(({ file }) => file));
    const files = located.map((file) => path.relative(cwd, file) || '.');
    const asked = Option.all(words.filter(({ file }) => Option.isNone(file)).map(({ word }) => word.text));
    const matches = Option.match(asked, { onNone: () => [], onSome: (given) => matchSteps(steps, invocation, given) });
    const match = Option.filter(Array.head(matches), () => matches.length === 1 && Array.isReadonlyArrayNonEmpty(files));
    const routed = yield* Option.match(match, { onNone: () => Effect.succeed(false), onSome: ({ mode, step }) => plansFiles(step, mode, files, cwd) });
    const rewrites = Option.toArray(Option.filter(Option.all([match, extentOf(invocation)]), () => routed)).map(([{ step, mode }, span]): Verdict<'Shell'> => ({ edit: (editor) => [editor.replace(span, Array.make('hk', mode, '--step', step, ...files))] }));
    const leading = Option.all(Array.takeWhile(words, ({ word, file }) => Option.isNone(file) && !word.test(/^-/u)).map(({ word }) => word.text));
    const command = Option.filter(
        Option.map(leading, (given) => given.join(' ')),
        () => Array.isReadonlyArrayEmpty(rewrites) && Array.isReadonlyArrayNonEmpty(files),
    );
    const owners = Option.match(command, { onNone: () => [], onSome: (given) => stepsRunning(steps, invocation, given) });
    const isFile = (word: string) =>
        Effect.orElseSucceed(
            Effect.map(fs.stat(path.resolve(root, word)), ({ type }) => type === 'File'),
            () => false,
        );
    const denials = yield* Effect.forEach(
        owners,
        Effect.fnUntraced(function* ({ step, argv, fixes }) {
            const passed = yield* Effect.filter(argv.slice(1), isFile);
            const missing = passed.filter((word) => !located.includes(path.resolve(root, word)));
            const mode = fixes && invocation.operands.some(({ roles }) => roles.includes('write')) ? 'fix' : 'check';
            const planned = Array.isReadonlyArrayNonEmpty(missing) && (yield* plansFiles(step, mode, files, cwd));
            return planned ? [{ subject: invocation.label, deny: `runs without ${missing.join(', ')}`, next: new Call({ tool: 'Bash', given: { command: ['hk', mode, '--step', step, ...files].join(' ') } }) }] : [];
        }),
    );
    return [...rewrites, ...denials.flat()];
});
const readLauncher = Effect.fnUntraced(function* (tidy: Invocation, row: Row, graph: Graph, shell: Shell['Service'], dialect: Dialect) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = folderOf(graph, path, row);
    const scripts = yield* Effect.forEach(row.runs._tag === 'Commands' ? row.runs.lines : [], (line) => shell.read(line, { dialect, cwd: folder }));
    const commands = (yield* Effect.forEach(scripts, ({ invocations }) => invocations)).flat();
    const list = (flag: string) => Array.getSomes(commands.flatMap((command) => command.values(flag)).map(({ text }) => text));
    const launchers = list('-D')
        .map((define) => define.slice(define.indexOf('=') + 1).split(';'))
        .filter(([program = '']) => tidy.runs(path.basename(program)));
    const launched = (yield* Effect.forEach(launchers, (words) => Effect.flatMap(shell.script(dialect)`${words}`, ({ invocations }) => invocations))).flat();
    const configs = yield* locate(
        launched.flatMap((launcher) => launcher.values('--config-file')),
        folder,
        graph.root,
    );
    const databases = Array.dedupe(list('--build').map((tree) => path.resolve(folder, tree, 'compile_commands.json')));
    return {
        configs: Array.dedupe(Array.getSomes(configs.map(({ file }) => file))),
        switches: Array.dedupe(Array.getSomes(launched.flatMap(({ flags }) => flags.filter(({ flag }) => flag.arity === 'none')).map(({ spelled }) => spelled.text))),
        databases,
        built: yield* Effect.filter(databases, (database) => Effect.orElseSucceed(fs.exists(database), () => false)),
    };
});
const routeUnits = Effect.fnUntraced(function* (tidy: Invocation, graph: Graph, cwd: string, shell: Shell['Service'], dialect: Dialect) {
    const path = yield* Path.Path;
    const operands = tidy.operands.filter(({ word }) => !tidy.rest.includes(word));
    const [sources, settings, builds] = yield* Effect.all([
        locate(
            operands.map(({ word }) => word),
            cwd,
            graph.root,
        ),
        locate(tidy.values('--config-file'), cwd, graph.root),
        locate(tidy.values('-p'), cwd, graph.root),
    ]);
    const filesOf = (words: typeof sources) => Array.getSomes(words.map(({ file }) => file));
    const isKnown = (words: typeof sources) => words.every(({ word }) => Option.isSome(word.text));
    const [units, named, folders] = [filesOf(sources), filesOf(settings), filesOf(builds)];
    const fixed = tidy.words.some((word) => word.spells('--'));
    const flags = tidy.flags.map(({ flag, spelled, values }) => ({ flag, words: Option.getOrElse(Option.all([spelled, ...values.filter(({ node }) => Option.isSome(node))].map(({ text }) => text)), Array.empty<string>) }));
    const verb = operands.some(({ roles }) => roles.includes('write')) ? 'fix' : 'check';
    const owners = Array.dedupe(units.flatMap((unit) => Option.toArray(graph.owner(unit))));
    const rows = owners.flatMap((owner) => Option.toArray(Option.all({ launch: Option.fromNullishOr(graph.tasks.get(`${owner}:fix--${tidy.label}`)), target: Option.fromNullishOr(graph.tasks.get(`${owner}:${verb}--${tidy.label}`)) })));
    const denials = yield* Effect.forEach(
        rows,
        Effect.fnUntraced(function* ({ launch, target }) {
            const { configs, switches, databases, built } = yield* readLauncher(tidy, launch, graph, shell, dialect);
            const configured = !isKnown(settings) || Array.isReadonlyArrayEmpty(configs) || configs.some((config) => named.includes(config));
            const compiled = !fixed && (isKnown(builds) ? Array.cartesian(built, folders).some(([database, folder]) => covers(path, path.dirname(database), folder)) : Array.isReadonlyArrayNonEmpty(built));
            const missing = [...(configured ? [] : Array.take(configs, 1)), ...(compiled ? [] : databases)].map((file) => path.relative(cwd, file));
            const config = Array.take(configs, 1).map((file) => `--config-file=${path.relative(cwd, file)}`);
            const kept = flags.filter(({ flag }) => !flag.spells('-p', '--config', '--config-file', ...switches)).flatMap(({ words }) => words);
            const owned = units.filter((unit) => Option.contains(graph.owner(unit), target.project)).map((unit) => path.relative(cwd, unit));
            const command = Array.match(built, {
                onEmpty: () => restate(graph, [target], [], false),
                onNonEmpty: ([database]) => [tidy.label, ...switches, ...config, '-p', path.relative(cwd, path.dirname(database)) || '.', ...kept, ...owned],
            });
            return Array.isReadonlyArrayEmpty(missing) ? [] : [{ subject: tidy.label, deny: `runs without ${missing.join(', ')}`, next: new Call({ tool: 'Bash', given: { command: CommandLine.display(command) } }) }];
        }),
    );
    return denials.flat();
});
const resolveCrates = Effect.fnUntraced(function* (cargo: Invocation, cwd: string) {
    const path = yield* Path.Path;
    const named = Array.getSomes(cargo.values('-p', '--package').map(({ text }) => text));
    const metadata = Schema.decodeOption(Metadata)((yield* execute(cwd)(['cargo', 'metadata', '--no-deps', '--format-version', '1'])).stdout);
    const crates = Option.match(metadata, { onNone: () => [], onSome: ({ packages }) => packages.map(({ name, manifest_path }) => ({ name, folder: path.dirname(manifest_path) })) });
    const owning = Array.findFirst(
        crates.toSorted((left, right) => right.folder.length - left.folder.length),
        ({ folder }) => covers(path, folder, cwd),
    );
    const chosen = Option.all(
        named.map((name) =>
            Option.map(
                Array.findFirst(crates, (crate) => crate.name === name),
                ({ folder }) => path.relative(cwd, folder) || '.',
            ),
        ),
    );
    return Match.value({ all: cargo.has('--all') || Option.exists(metadata, ({ workspace_root }) => cwd === workspace_root && Array.isReadonlyArrayEmpty(named)), named: Array.isReadonlyArrayNonEmpty(named) }).pipe(
        Match.when({ all: true }, () => Option.some(['--all'])),
        Match.when({ named: true }, () => chosen),
        Match.orElse(() => Option.map(owning, ({ folder }) => [path.relative(cwd, folder) || '.'])),
    );
});
const listOpened = Function.memoize((rows: Graph['tasks']) => {
    const listed = Array.fromIterable(rows.values());
    const runs = listed.flatMap((row) => collectLines(row.options).flatMap((words) => (words.includes('-workspace') ? [{ row, words }] : [])));
    return runs.map(({ row, words: [program = '', ...words] }) => ({
        program,
        project: row.project,
        workspace: words[words.indexOf('-workspace') + 1] ?? '',
        root: row.root,
        packages: listed.flatMap(({ project, options: { package: folder } }) => (project === row.project && Predicate.isString(folder) ? [folder] : [])),
    }));
});
const findPackage = Effect.fnUntraced(function* (graph: Graph, folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const listed = listOpened(graph.tasks).filter(({ packages }) => packages.some((member) => path.join(graph.root, member) === folder));
    const opened = yield* Effect.filter(listed, ({ workspace }) => Effect.orElseSucceed(fs.exists(path.join(graph.root, workspace)), () => false));
    return Array.dedupe(opened.map(({ project }) => project));
});
const findWorkspace = Effect.fnUntraced(function* (tool: Invocation, invocations: Judged['invocations']) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const given = tool.flags.filter(({ spelled }) => spelled.test(CONTAINER));
    const holders = invocations.filter((other) => other !== tool && other.leaves.includes(tool));
    const direct = holders.every(({ arguments: held }) => held.positional.some(({ slot }) => slot.roles.includes('command')) && Array.isReadonlyArrayEmpty(held.collect('host', 'container')));
    const whole = tool.operands.every(({ word }) => Option.isSome(word.text) || !CONTAINERS.some((spelling) => spelling.startsWith(word.field.prefix)));
    const cleans = tool.operands.some(({ word }) => word.spells('clean'));
    const stated = Array.match(given, { onEmpty: () => tool.has('-scheme', '-list') && !cleans, onNonEmpty: ({ length }) => length === 1 && (tool.has('-workspace') || (tool.has('-project') && !cleans)) });
    const cwd = yield* Effect.fromOption(Option.filter(tool.cwd, () => stated && direct && whole));
    const entries = yield* fs.readDirectory(cwd);
    const graph = yield* Effect.flatMap(readGraph(cwd), Effect.fromOption);
    const inRoot = (folder: string) => path.join(graph.root, folder);
    const opened = yield* Effect.filter(listOpened(graph.tasks), ({ program, workspace }) => Effect.orElseSucceed(tool.runs(program) ? fs.exists(inRoot(workspace)) : Effect.succeed(false), () => false));
    const named = (flag: string) => Array.getSomes(tool.values(flag).map(({ text }) => text)).map((text) => path.resolve(cwd, text));
    const lists = (names: readonly string[], extension: string) => names.filter((name) => path.extname(name) === extension);
    const bare = given.length === 0 && Array.isReadonlyArrayEmpty(lists(entries, '.xcworkspace'));
    const [beside, scheme] = [bare ? lists(entries, '.xcodeproj') : [], tool.has('-scheme') && !tool.has('-target', '-alltargets', '-list')];
    const projects = yield* Effect.filter(scheme ? [...beside.map((name) => path.join(cwd, name)), ...named('-project')] : [], (file) => Effect.map(Effect.orElseSucceed(fs.readDirectory(path.dirname(file)), Array.empty<string>), (siblings) => Equal.equals(lists(siblings, '.xcodeproj'), [path.basename(file)])));
    const written = Array.getSomes(invocations.flatMap(({ writes }) => writes).map(({ text }) => text));
    const isMade = (file: string) => written.some((made) => covers(path, file, made) || covers(path, made, file));
    const missing = yield* Effect.filter(named('-workspace'), (file) => Effect.map(fs.exists(file), (exists) => !exists && covers(path, graph.root, file) && !isMade(file)));
    const found = opened.filter(
        ({ workspace, root, packages }) => missing.some((file) => path.basename(file) === path.basename(workspace)) || projects.some((file) => path.dirname(file) === inRoot(root)) || (bare && Array.isReadonlyArrayEmpty(beside) && entries.includes('Package.swift') && packages.some((folder) => inRoot(folder) === cwd)),
    );
    const [workspace] = yield* Effect.fromOption(Option.liftPredicate(Array.dedupe(found.map((open) => inRoot(open.workspace))), Predicate.isTupleOf(1)));
    return path.relative(cwd, workspace);
});

// --- [RULES] ---------------------------------------------------------------------------

const tasks: Table = {
    'nx.publish': {
        program: 'nx',
        decide: (nx) =>
            Option.exists(Array.head([...nx.subcommands, ...nx.operands.map(({ word }) => word)]), (command) => command.spells('run', 'run-many', 'affected', 'nx-release-publish')) && nx.words.some((word) => word.test(/(?:^|[:,=])nx-release-publish(?:,|$)/u))
                ? [{ subject: 'nx-release-publish', deny: 'publishes dependencies for real', next: new Call({ tool: 'Bash', given: { command: 'nx release' } }) }]
                : [],
    },
    'nx.skip-sync': {
        program: 'nx',
        decide: Effect.fnUntraced(function* (nx, { shell, script }) {
            const stmt = Option.filter(nx.node, () => nx.has('--skip-sync'));
            const sync = yield* Effect.transposeOption(Option.map(stmt, () => shell.script(script.dialect)`nx sync`));
            return Option.toArray(Option.all([sync, stmt])).flatMap(([command, skipped]) => [
                { drop: ['--skip-sync'] },
                { edit: (editor) => [editor.precede(command, '&&', skipped)] },
                { subject: '--skip-sync', note: 'became nx sync before the command: a skipped sync leaves tsconfig references stale', once: 'agent' as const },
            ]);
        }),
    },
    'nx.bounded': {
        program: 'nx',
        decide: Effect.fnUntraced(function* (nx) {
            const timed = nx.within.length === 1 && nx.within.every((within) => within._tag === 'Wrapper' && within.name === 'timeout');
            const graph = yield* readGraphOf(nx, timed);
            const rows = Option.toArray(graph).flatMap((found) => resolveRows(nx, found).flatMap((row) => expandRow(found, row)));
            const verb = Option.getOrElse(nx.operand(), () => '');
            const prints = (verb === 'show' && !nx.has('--web')) || (verb === 'graph' && nx.words.some((word) => word.test(/^--(?:file|print)(?:=|$)/u)));
            const finite = prints || finiteVerbs.has(verb) || (Array.isReadonlyArrayNonEmpty(rows) && rows.every(({ continuous }) => !continuous));
            return Option.toArray(Option.filter(launcherOf(nx), () => timed && finite)).flatMap((launcher) => [
                { edit: (editor) => [editor.remove(launcher)] },
                { subject: 'timeout before nx', note: 'left the call: its kill loses unfinished tasks of a run that ends by itself; a foreground call past its timeout moves to the background and notifies, TaskStop ends a hung run', once: 'agent' as const },
            ]);
        }),
    },
    'nx.aggregate': {
        program: 'nx',
        decide: Effect.fnUntraced(function* (nx) {
            const graph = yield* readGraphOf(nx, nx.rest.length > 0);
            const configuration = Option.flatMap(Array.head(nx.values('-c')), ({ text }) => text);
            const aggregates = Option.toArray(graph).flatMap((found) => resolveRows(nx, found).flatMap((row) => toolsOf(found, row, configuration)));
            const tools = Array.dedupe(aggregates.flatMap(({ tools: members }) => members));
            const many = Option.exists(nx.operand(), (verb) => verb === 'run-many' || verb === 'affected');
            const sole = Option.filter(Array.head(tools), () => aggregates.every(({ tools: members }) => members.length === 1));
            const target = Option.flatMap(many ? Array.head(nx.values('-t')) : Option.none(), ({ node }) => node);
            const address = Option.all([Option.flatMap(Array.get(nx.operands, 0), ({ word }) => word.node), Option.flatMap(Array.get(nx.operands, 1), ({ word }) => word.node)]);
            return Option.match(Array.head(aggregates), {
                onNone: () => [],
                onSome: ({ project, target: name }) =>
                    Match.value({ tool: Option.getOrUndefined(sole), target: Option.getOrUndefined(target), address: Option.getOrUndefined(address) }).pipe(
                        Match.when({ tool: Match.string, target: Match.defined }, ({ tool, target: word }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.replace(word, [tool])] }]),
                        Match.when({ tool: Match.string, address: Match.defined }, ({ tool, address: span }): readonly Verdict<'Shell'>[] => (many ? [] : [{ edit: (editor) => [editor.replace(span, ['run', `${project}:${tool}`])] }])),
                        Match.orElse((): readonly Verdict<'Shell'>[] => [{ subject: `nx ${name}`, deny: `runs ${tools.length} tools, arguments after -- reach none of them`, values: { instead: `pass them to one of: ${tools.map((tool) => `nx run ${project}:${tool}`).join(', ')}` } }]),
                    ),
            });
        }),
    },
    'nx.target': {
        action: 'Shell',
        decide: Effect.fnUntraced(function* (_, { invocations, action }) {
            const raw = invocations.filter((invocation) => action.run !== 'monitored' && isRaw(invocation, BOUNDED_PROGRAMS) && invocation.rest.length === 0 && !Option.exists(invocation.stage, ({ index, count }) => index < count - 1));
            const verdicts = yield* Effect.forEach(
                raw.flatMap((invocation) => Option.toArray(Option.map(invocation.cwd, (folder) => [invocation, folder] as const))),
                ([invocation, folder]) => Effect.flatMap(readGraph(folder), Option.match({ onNone: () => Effect.succeed<readonly Verdict<'Shell'>[]>([]), onSome: (graph) => route(invocation, graph, folder) })),
            );
            return verdicts.flat();
        }),
    },
    'hk.step': {
        action: 'Shell',
        decide: Effect.fnUntraced(function* (_, { invocations, action, cwd }) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const raw = invocations.filter((invocation) => action.run !== 'monitored' && isRaw(invocation, LAUNCHER_PROGRAMS) && Option.isNone(invocation.stage));
            const root = Array.isReadonlyArrayNonEmpty(raw) ? yield* findUp(cwd, '.git') : Option.none();
            const declared = yield* Option.match(root, { onNone: () => Effect.succeed(''), onSome: (folder) => Effect.orElseSucceed(fs.readFileString(path.join(folder, '.config/hk.pkl')), () => '') });
            const named = raw.filter((invocation) => Option.exists(invocation.name, (name) => declared.includes(`"${name}"`)));
            const steps = yield* Option.match(
                Option.filter(root, () => Array.isReadonlyArrayNonEmpty(named)),
                { onNone: () => Effect.succeed<Steps>({}), onSome: readSteps },
            );
            const located = named.flatMap((invocation) => Option.toArray(Option.map(invocation.cwd, (at) => ({ invocation, at }))));
            const verdicts = yield* Effect.forEach(Array.cartesian(Option.toArray(root), located), ([folder, { invocation, at }]) => routeStep(invocation, steps, folder, at));
            return verdicts.flat();
        }),
    },
    'cargo.fmt': {
        program: 'cargo',
        aliases: ['cargo-fmt'],
        decide: Effect.fnUntraced(function* (cargo) {
            const formats = cargo.runs('cargo-fmt') || cargo.path[0] === 'fmt' || Option.contains(cargo.operand(), 'fmt');
            const mode = cargo.has('--check') ? 'check' : 'fix';
            const cwd = Option.filter(cargo.cwd, () => formats);
            const root = yield* Option.match(cwd, { onNone: () => Effect.succeedNone, onSome: (folder) => findUp(folder, '.git') });
            const steps = yield* Option.match(root, { onNone: () => Effect.succeed<Steps>({}), onSome: readSteps });
            const step = Array.findFirst(Record.toEntries(steps), ([, modes]) => argvOf(modes[mode])[0] === 'rustfmt');
            const folders = yield* Option.match(Option.all([step, cwd]), { onNone: () => Effect.succeedNone, onSome: ([, folder]) => resolveCrates(cargo, folder) });
            const known = cargo.only('--check', '-p', '--package', '--all') && cargo.rest.length === 0 && cargo.operands.length <= 1;
            return Match.value({ step: Option.getOrUndefined(step), routed: Option.getOrUndefined(Option.all([step, folders])), span: Option.getOrUndefined(Option.filter(extentOf(cargo), () => known)) }).pipe(
                Match.when({ routed: Match.defined, span: Match.defined }, ({ routed: [[name], crates], span }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.replace(span, Array.make('hk', mode, '--step', name, ...crates))] }]),
                Match.when({ routed: Match.defined }, ({ routed: [[name], crates] }): readonly Verdict<'Shell'>[] => [{ subject: 'cargo fmt', deny: 'has no hk form', next: new Call({ tool: 'Bash', given: { command: ['hk', mode, '--step', name, ...crates].join(' ') } }) }]),
                Match.when({ step: Match.defined }, (): readonly Verdict<'Shell'>[] => [{ subject: 'cargo fmt', deny: 'resolves no crate here', values: { instead: 'pass --package <crate>, or run it in the crate folder' } }]),
                Match.orElse((): readonly Verdict<'Shell'>[] => []),
            );
        }),
    },
    'clang-tidy.target': {
        program: 'clang-tidy',
        decide: Effect.fnUntraced(function* (tidy, { shell, script }) {
            const graph = yield* readGraphOf(tidy, Array.isReadonlyArrayNonEmpty(tidy.operands));
            return yield* Option.match(Option.all([graph, tidy.cwd]), { onNone: () => Effect.succeed<readonly Verdict<'Shell'>[]>([]), onSome: ([found, cwd]) => routeUnits(tidy, found, cwd, shell, script.dialect) });
        }),
    },
    'xcodebuild.container': {
        program: 'xcodebuild',
        decide: Effect.fnUntraced(
            function* (tool, { invocations }) {
                const head = yield* Effect.fromOption(tool.head);
                const runs = invocations.filter((other) => Option.exists(tool.name, (name) => other.runs(name)));
                const all = runs.filter((other) => Option.contains(other.head, head));
                const visits = yield* Effect.fromOption(Option.liftPredicate(all, (own) => own.length === runs.length || !runs.some(({ background }) => background)));
                const found = yield* Effect.forEach(visits, (visit) => findWorkspace(visit, invocations));
                const [workspace] = yield* Effect.fromOption(Option.liftPredicate(Array.dedupe(found), Predicate.isTupleOf(1)));
                const given = Array.head(tool.flags.filter(({ flag }) => flag.spells(...CONTAINERS)));
                const words = Array.make('-workspace', workspace);
                return Option.toArray(
                    Option.match(given, {
                        onNone: () => Option.some<Verdict<'Shell'>>({ edit: (editor) => [editor.after(head, words)] }),
                        onSome: ({ spelled, values }) => Option.map(Option.all([spelled.node, Option.flatMap(Array.last(values), ({ node }) => node)]), (span): Verdict<'Shell'> => ({ edit: (editor) => [editor.replace(span, words)] })),
                    }),
                );
            },
            Effect.catchTag(['NoSuchElementError', 'PlatformError'], () => Effect.succeed<readonly Verdict<'Shell'>[]>([])),
        ),
    },
    'swift.package': {
        program: 'swift',
        path: [['build', 'test']],
        decide: Effect.fnUntraced(function* (swift) {
            const path = yield* Path.Path;
            const plain = isRaw(swift, BOUNDED_PROGRAMS) && swift.only('--package-path', '--quiet') && Array.isReadonlyArrayEmpty(swift.operands) && Option.isNone(swift.stage);
            const graph = yield* readGraphOf(swift, plain);
            const given = Array.match(swift.values('--package-path'), { onEmpty: () => Option.some('.'), onNonEmpty: ([folder]) => folder.text });
            const folder = Option.map(Option.all([swift.cwd, given]), ([cwd, named]) => path.resolve(cwd, named));
            const projects = yield* Option.match(Option.all([graph, folder]), { onNone: () => Effect.succeed(Array.empty<string>()), onSome: ([found, at]) => findPackage(found, at) });
            const project = Option.filter(Array.head(projects), () => projects.length === 1);
            const verb = Array.head(swift.path);
            return Option.toArray(Option.all([graph, project, verb, extentOf(swift)])).flatMap(([found, name, action, span]): readonly Verdict<'Shell'>[] => (found.tasks.has(`${name}:${action}`) ? [{ edit: (editor) => [editor.replace(span, Array.make('nx', action, name))] }] : []));
        }),
    },
    'pulumi.deploy': {
        program: 'pulumi',
        decide: Effect.fnUntraced(function* (pulumi) {
            const verb = Option.getOrElse(
                Option.orElse(Array.head(pulumi.path), () => pulumi.operand()),
                () => '',
            );
            const operation = Record.get(stackOperations, verb);
            const graph = yield* readGraphOf(pulumi, Option.isSome(operation));
            return Option.toArray(Option.all([operation, graph, pulumi.cwd])).flatMap(([{ aggregate, args, applies }, found, cwd]): readonly Verdict<'Shell'>[] => {
                const target = `${aggregate}--pulumi`;
                const deployable = Array.dedupe(
                    found.tasks
                        .values()
                        .filter((row) => row.target === target)
                        .map(({ project }) => project),
                );
                const owner = Option.firstSomeOf([Option.filter(found.owner(cwd), (project) => deployable.includes(project)), Option.filter(Array.head(deployable), () => deployable.length === 1)]);
                const project = Option.getOrElse(owner, () => `<${deployable.join('|')}>`);
                const stack = Option.flatMap(Array.head(pulumi.values('--stack')), ({ text }) => text);
                const words = Array.isReadonlyArrayEmpty(args) && Option.isNone(stack) ? Array.make('nx', aggregate, project) : Array.make('nx', 'run', `${project}:${target}`, ...args, ...Option.toArray(Option.map(stack, (name) => `--stack=${name}`)));
                const derived = Option.isSome(owner) && pulumi.only(...stackFlags) && (!applies || (pulumi.has('--yes', '-y', '--skip-preview') && Option.isSome(stack)));
                return Option.match(
                    Option.filter(pulumi.span, () => derived),
                    {
                        onSome: (span) => [{ edit: (editor) => [editor.replace(span, words)] }],
                        onNone: () => [{ subject: `pulumi ${verb}`, deny: 'skips the stack programs Nx builds first', ...Option.match(owner, { onNone: () => ({ values: { instead: `run ${words.join(' ')}` } }), onSome: () => ({ next: new Call({ tool: 'Bash', given: { command: words.join(' ') } }) }) }) }],
                    },
                );
            });
        }),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { tasks };
