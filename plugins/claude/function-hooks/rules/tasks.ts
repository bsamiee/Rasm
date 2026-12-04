import type { Table, Verdict } from '@rasm/agent-policy/policy';
import { Call } from '@rasm/agent-report';
import { Shell } from '@rasm/shell';
import { posix } from '@rasm/shell/dialect';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Cache, Config, Effect, FileSystem, Filter, Function, Match, Option, Path, Predicate, Record, Schema, String } from 'effect';
import type { CallExpr, Word } from 'sh-syntax';
import { readProjectGraph } from '#/rules/project-graph';
import { covers, execute } from '#/rules/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Graph = Effect.Success<ReturnType<typeof readProjectGraph>>;
type Row = NonNullable<ReturnType<Graph['tasks']['get']>>;
type Steps = (typeof Hooks.Type)['steps'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAUNCHERS: ReadonlySet<string> = new Set(['', 'pnpm exec', 'npx', 'uv run', 'mise exec', 'pixi run', 'npm exec']);
const LAUNCHER_PROGRAMS: ReadonlySet<string> = new Set([...LAUNCHERS].flatMap((launcher) => launcher.split(' ').slice(0, 1).filter(String.isNonEmpty)));
const BOUNDED_PROGRAMS: ReadonlySet<string> = new Set([...LAUNCHER_PROGRAMS, 'timeout']);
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
    const folder = yield* Config.String('NX_WORKSPACE_DATA_DIRECTORY').pipe(
        Config.orElse(() => Config.String('NX_PROJECT_GRAPH_CACHE_DIRECTORY')),
        Config.withDefault('.nx/workspace-data'),
    );
    const file = path.resolve(root, folder, 'project-graph.json');
    const holder = yield* findUp(path.dirname(file), 'nx.json');
    const own = Option.liftPredicate(file, () => Option.getOrElse(holder, () => root) === root);
    return yield* Effect.flatMap(Effect.fromOption(own), (at) => readProjectGraph(root, at));
}, Effect.option);
const readGraphOf = (invocation: Invocation, isWanted: boolean) =>
    Option.match(
        Option.filter(invocation.cwd, () => isWanted),
        { onNone: () => Effect.succeedNone, onSome: readGraph },
    );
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
const expandRow = (graph: Graph, row: Row): readonly Row[] => [row, ...row.members.flatMap((member) => Array.fromNullishOr(graph.tasks.get(`${row.project}:${member}`))).flatMap((member) => expandRow(graph, member))];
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
        Array.every((word) => PLAIN_WORD.test(word)),
    );
    return Option.getOrElse(help, Array.empty<string>).flatMap((program, at, words) => {
        const [asking, named] = Array.partition(
            words.slice(at + 1),
            Filter.fromPredicate((word: string) => word.startsWith('-')),
        );
        return LAUNCHERS.has(words.slice(0, at).join(' ')) ? [{ row, program, named, asking, stated: named.join(' ') }] : [];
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
const readHelp = Effect.fnUntraced(function* (graph: Graph, help: ReturnType<typeof helpsOf>[number]) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { row, program, named } = help;
    const commands = Array.isReadonlyArrayNonEmpty(row.lines) ? (yield* Effect.forEach(row.lines, (line) => Cache.get(readWords, line))).flat() : collectLines(row.options).map(Array.map(Option.some));
    const isNamed = (word: Option.Option<string>) => Option.contains(word, program) || Option.exists(Array.head(named), (first) => Option.contains(word, first));
    const found = commands.flatMap((line) => Option.toArray(Option.map(Array.findFirstIndex(line, isNamed), (index) => line.slice(Option.contains(line[index] ?? Option.none(), program) ? index + 1 : index))));
    const lines = Array.isReadonlyArrayEmpty(found) ? [new Set<string>()] : found.flatMap((line) => Option.toArray(Option.map(Option.all(line), (words) => new Set(words))));
    const configured = lines.reduce((all, line) => all.union(line), new Set<string>());
    const resolved = configured
        .values()
        .map((word) => path.resolve(row.cwd, word))
        .filter((file) => covers(path, graph.root, file));
    return { ...help, lines, configured, paths: yield* Effect.filter(Array.dedupe(resolved.toArray()), (file) => Effect.orElseSucceed(fs.exists(file), () => false)) };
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
    const aggregate = Array.findFirst(graph.tasks.values(), ({ project, members }) => project === first.project && members.includes(first.target));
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
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const volume = path.parse(graph.root).root;
    const operands = yield* locate(
        invocation.operands.map(({ word }) => word),
        cwd,
        volume,
    );
    const values = yield* Effect.forEach(invocation.flags, (flag) => locate(flag.values, cwd, volume));
    const flags = Array.zipWith(invocation.flags, values, ({ spelled, values: given }, located) => {
        const written = Option.all([spelled, ...given.filter(({ node }) => Option.isSome(node))].map(({ text }) => text));
        return { spelling: spelled.text, known: Option.isSome(written), words: Option.getOrElse(written, Array.empty<string>), paths: Array.getSomes(located.map(({ file }) => file)) };
    });
    const files = Array.getSomes(operands.map(({ file }) => file));
    const paths = [...files, ...flags.flatMap(({ paths: given }) => given)];
    const said = [...invocation.path, ...operands.flatMap(({ word, file }) => (Option.isSome(file) ? [] : Option.toArray(word.text)))];
    const running = listHelps(graph.tasks).filter((help) => invocation.runs(help.program));
    const helps = yield* Effect.forEach(
        running.filter((help) => help.stated === said.join(' ')),
        (help) => readHelp(graph, help),
    );
    const direct = Array.dedupe((Array.isReadonlyArrayEmpty(paths) ? [cwd] : paths).flatMap((at) => Option.toArray(graph.owner(at))));
    const below = Array.isReadonlyArrayEmpty(paths) && !helps.some(({ row }) => row.cached && direct.includes(row.project)) ? Array.dedupe(helps.filter(({ row }) => row.cached && covers(path, cwd, row.folder)).map(({ row }) => row.project)) : [];
    const widened = Array.isReadonlyArrayNonEmpty(below);
    const owners = widened ? below : direct;
    const peers = helps.filter(({ row }) => owners.includes(row.project));
    const asked = new Set(flags.flatMap(({ spelling }) => Option.toArray(spelling)));
    const written = new Set(flags.flatMap(({ words }) => words));
    const known = flags.every((flag) => flag.known) && operands.every(({ word }) => Option.isSome(word.text));
    const namedIn = (folder: string) => new Set([...written, ...said, ...files.map((file) => path.relative(folder, file) || '.')]);
    const fits = (help: (typeof peers)[number]) => {
        const others = peers.filter(({ row }) => row.project === help.row.project && row.target !== help.row.target);
        const named = namedIn(help.row.cwd);
        const consumed = flags.filter(({ words }) => !words.every((word) => help.configured.has(word))).every(({ paths: given }) => given.every((file) => file === help.row.cwd || file === help.row.folder || help.configured.has(path.relative(help.row.cwd, file))));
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
    const inner = files.filter((file) => !picks.some((pick) => file === pick.folder || absorbed.has(path.relative(pick.cwd, file) || '.')));
    const forwarded = [...flags.flatMap(({ words, paths: given }) => (Array.isReadonlyArrayNonEmpty(given) ? [] : words)).filter((word) => !absorbed.has(word)), ...Array.take(picks, 1).flatMap((pick) => inner.map((file) => path.relative(pick.cwd, file) || '.'))];
    const narrowed = Array.isReadonlyArrayNonEmpty(inner) && (picks.length !== 1 || widened);
    const last = !Option.exists(invocation.stage, ({ index, count }) => index < count - 1);
    const ready = Option.filter(
        Option.all([Option.liftPredicate(picks, Array.isArrayNonEmpty), extentOf(invocation)]),
        ([chosen]) => last && (widened || chosen.length === owners.length) && chosen.every(({ target }) => target === chosen[0].target) && !narrowed && ((chosen.length === 1 && !widened) || Array.isReadonlyArrayEmpty(forwarded)),
    );
    const exact = Match.value({ several: Option.getOrUndefined(Array.findFirst(owned, ([, own]) => own.length > 1)), ready: Option.getOrUndefined(ready) }).pipe(
        Match.when({ several: Match.defined }, ({ several: [owner, own] }): readonly Verdict<'Shell'>[] => [{ subject: invocation.label, deny: `matches more than one target of ${owner}`, values: { instead: `run one of: ${own.map((row) => `nx run ${row.project}:${row.target}`).join(', ')}` } }]),
        Match.when({ ready: Match.defined }, ({ ready: [chosen, span] }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.replace(span, restate(graph, chosen, forwarded, widened && cwd === graph.root))] }]),
        Match.orElse((): readonly Verdict<'Shell'>[] => []),
    );
    const judged = Array.isReadonlyArrayEmpty(exact) && known && !running.some(({ asking }) => invocation.has(...asking));
    const performs = ({ named }: (typeof running)[number]) => Array.isReadonlyArrayNonEmpty(named) && named.every((word, at) => said[at] === word);
    const subject = Array.isReadonlyArrayEmpty(paths) ? [cwd] : paths;
    const covered = (at: string) => subject.some((given) => covers(path, at, given));
    const lost = yield* Effect.filter(judged ? Array.getSomes(invocation.reads.map(({ text }) => text)) : [], (file) => Effect.map(Effect.orElseSucceed(fs.exists(file), Function.constTrue), (exists) => !exists && covers(path, graph.root, file)));
    const own = running.filter((help) => judged && performs(help) && direct.includes(help.row.project));
    const acting = yield* Effect.forEach(judged && running.some(performs) && (Array.isReadonlyArrayEmpty(own) || Array.isReadonlyArrayNonEmpty(lost)) ? running : [], (help) => readHelp(graph, help));
    const moved = new Set(lost.map((file) => path.basename(file)));
    const projects = new Set(acting.filter((help) => help.paths.some((at) => subject.includes(at) || moved.has(path.basename(at)))).map(({ row }) => row.project));
    const doing = yield* Effect.forEach(
        Array.dedupe([...own, ...listHelps(graph.tasks).filter((help) => performs(help) && projects.has(help.row.project))]).filter(({ row }) => row.cached),
        (help) => readHelp(graph, help),
    );
    const helped = new Set(running.map(({ row }) => row));
    const verb = invocation.operands.some(({ roles }) => roles.includes('write')) ? 'fix' : 'check';
    const inside = Array.dedupe(judged ? files.flatMap((file) => Option.toArray(graph.owner(file))) : []).flatMap((owner) => Array.fromNullishOr(graph.tasks.get(`${owner}:${verb}--${invocation.label}`)));
    const refused = Array.dedupeWith(
        [...doing.filter(({ paths: named }) => Array.isReadonlyArrayNonEmpty(named) && !named.some(covered)).map(({ row, paths: named }) => ({ row, skipped: named })), ...inside.filter((row) => !helped.has(row)).map((row) => ({ row, skipped: Array.empty<string>() }))],
        (left, right) => left.row === right.row,
    );
    const commands = Array.dedupe(refused.map(({ row }) => restate(graph, [row], [], false).join(' ')));
    const skipped = Array.dedupe(refused.flatMap((refusal) => refusal.skipped)).map((at) => path.relative(cwd, at) || '.');
    return Array.match(commands, {
        onEmpty: () => exact,
        onNonEmpty: ([command, ...others]): readonly Verdict<'Shell'>[] => [
            {
                subject: invocation.label,
                deny: Array.match(skipped, { onEmpty: () => 'runs outside its Nx task', onNonEmpty: (named) => `runs without ${named.join(', ')}` }),
                ...(Array.isReadonlyArrayEmpty(others) ? { next: new Call({ tool: 'Bash', given: { command } }) } : { values: { instead: `run one of: ${commands.join(', ')}` } }),
            },
        ],
    });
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

// --- [RULES] ---------------------------------------------------------------------------

const tasks: Table = {
    'nx.publish': {
        program: 'nx',
        decide: (nx) =>
            !nx.assigns.some(({ name, value }) => name === 'NX_DRY_RUN' && value.spells('true')) &&
            Option.exists(Array.head([...nx.subcommands, ...nx.operands.map(({ word }) => word)]), (command) => command.spells('run', 'run-many', 'affected', 'nx-release-publish')) &&
            nx.words.some((word) => word.test(/(?:^|[:,=])nx-release-publish(?:,|$)/u))
                ? [{ subject: 'nx-release-publish', deny: 'publishes dependencies for real under --dry-run', next: new Call({ tool: 'Bash', given: { command: 'NX_DRY_RUN=true nx run-many --targets=nx-release-publish --projects=<projects>' } }) }]
                : [],
    },
    'nx.skip-sync': {
        program: 'nx',
        decide: Effect.fnUntraced(function* (nx, { shell, script }) {
            const stmt = Option.filter(nx.node, () => nx.has('--skip-sync'));
            const sync = yield* Effect.transposeOption(Option.map(stmt, () => shell.script(script.dialect)`nx sync`));
            return Option.toArray(Option.all([sync, stmt])).flatMap(([command, skipped]) => [{ drop: ['--skip-sync'] }, { edit: (editor) => [editor.precede(command, '&&', skipped)] }, { subject: '--skip-sync', note: 'dropped, nx sync runs first, else generated files stay stale', once: 'agent' as const }]);
        }),
    },
    'nx.daemon': {
        action: 'Shell',
        decide: ({ tree }, { invocations }) =>
            invocations
                .flatMap(({ assigns }) => assigns.filter(({ name, value }) => name === 'NX_DAEMON' && value.spells('true')))
                .flatMap(({ value }) => Option.toArray(Option.flatMapNullishOr(value.node, (word) => tree.links.get(word)?.parent)))
                .flatMap((assign) => (assign.type === 'Assign' ? [{ edit: (editor) => [editor.remove(assign)] }, { subject: 'NX_DAEMON=true', note: 'dropped, it overrides useDaemonProcess of nx.json', once: 'agent' }] : [])),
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
                { subject: 'timeout before nx', note: 'dropped, its kill loses unfinished tasks, and a call past its own timeout runs on in the background until TaskStop', once: 'agent' as const },
            ]);
        }),
    },
    'nx.aggregate': {
        program: 'nx',
        decide: Effect.fnUntraced(function* (nx) {
            const graph = yield* readGraphOf(nx, nx.rest.length > 0);
            const aggregates = Option.toArray(graph).flatMap((found) => resolveRows(nx, found).filter(({ members }) => Array.isReadonlyArrayNonEmpty(members)));
            const tools = Array.dedupe(aggregates.flatMap(({ members }) => members));
            const many = Option.exists(nx.operand(), (verb) => verb === 'run-many' || verb === 'affected');
            const sole = Option.filter(Array.head(tools), () => aggregates.every(({ members }) => members.length === 1));
            const target = Option.flatMap(many ? Array.head(nx.values('-t')) : Option.none(), ({ node }) => node);
            const address = Option.all([Option.flatMap(Array.get(nx.operands, 0), ({ word }) => word.node), Option.flatMap(Array.get(nx.operands, 1), ({ word }) => word.node)]);
            return Option.match(Array.head(aggregates), {
                onNone: () => [],
                onSome: ({ project, target: name }) =>
                    Match.value({ tool: Option.getOrUndefined(sole), target: Option.getOrUndefined(target), address: Option.getOrUndefined(address) }).pipe(
                        Match.when({ tool: Match.string, target: Match.defined }, ({ tool, target: word }): readonly Verdict<'Shell'>[] => [{ edit: (editor) => [editor.replace(word, [tool])] }]),
                        Match.when({ tool: Match.string, address: Match.defined }, ({ tool, address: span }): readonly Verdict<'Shell'>[] => (many ? [] : [{ edit: (editor) => [editor.replace(span, ['run', `${project}:${tool}`])] }])),
                        Match.orElse((): readonly Verdict<'Shell'>[] => [{ subject: `nx ${name}`, deny: 'passes arguments after -- to none of its tools', values: { instead: many ? `pass -t one of: ${tools.join(', ')}` : `run one of: ${tools.map((tool) => `nx run ${project}:${tool}`).join(', ')}` } }]),
                    ),
            });
        }),
    },
    'nx.target': {
        action: 'Shell',
        decide: Effect.fnUntraced(function* (_, { invocations, action }) {
            const raw = invocations.filter((invocation) => action.run !== 'monitored' && isRaw(invocation, BOUNDED_PROGRAMS) && invocation.rest.length === 0);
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
                Match.when({ routed: Match.defined }, ({ routed: [[name], crates] }): readonly Verdict<'Shell'>[] => [{ subject: 'cargo fmt', deny: 'runs outside its hk step', next: new Call({ tool: 'Bash', given: { command: ['hk', mode, '--step', name, ...crates].join(' ') } }) }]),
                Match.when({ step: Match.defined }, (): readonly Verdict<'Shell'>[] => [{ subject: 'cargo fmt', deny: 'resolves no crate here', values: { instead: 'pass --package <crate>, or run in its folder' } }]),
                Match.orElse((): readonly Verdict<'Shell'>[] => []),
            );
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
                        onNone: () => [{ subject: `pulumi ${verb}`, deny: 'runs outside its Nx task', ...Option.match(owner, { onNone: () => ({ values: { instead: `run ${words.join(' ')}` } }), onSome: () => ({ next: new Call({ tool: 'Bash', given: { command: words.join(' ') } }) }) }) }],
                    },
                );
            });
        }),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { tasks };
