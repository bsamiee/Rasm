import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { devNull } from 'node:os';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import process, { argv } from 'node:process';
import { isDeepStrictEqual } from 'node:util';
import { type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext } from '@nx/devkit/internal';
import { Array, Formatter, Function, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { NxWorkspace } from '@rasm/nx/workspace';
import { InProcessTaskHasher } from 'nx/src/hasher/task-hasher';
import { WorkspaceContext } from 'nx/src/native';
import { ProjectGraphError } from 'nx/src/project-graph/error-types';
import { buildProjectGraphAndSourceMapsWithoutDaemon } from 'nx/src/project-graph/project-graph';
import { createProjectRootMappings } from 'nx/src/project-graph/utils/find-project-for-path';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

import { InferenceReport } from '#/inference-report';
import { Trace } from '#/trace';
import { TraceEvent } from '#/trace-event';

// --- [VALUES] --------------------------------------------------------------------------

const NAME = /\b[A-Z][A-Z\d]*(?:_[A-Z\d]+)+\b/gv;
const OTHER = '1000';
const HARNESS = /^(?:GRAPH_|NODE_|NX_)/v;
const PROCESSES = new Set(['spawn', 'spawnSync', 'execFile', 'execFileSync']);

// --- [TYPES] ---------------------------------------------------------------------------

interface Change {
    readonly kind: string;
    readonly subject: string;
    readonly apply: () => void;
    readonly undo: () => void;
}

const decodeEvents = Schema.decodeSync(Schema.Array(TraceEvent));
const decodeCache = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Struct({ code: Schema.String, nodes: Schema.Array(Schema.Struct({ file: Schema.String, stamp: Schema.String, ...Struct.Record(['sources', 'listings', 'installed'], Schema.Array(Schema.String)) })) })) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const [, , scratch = ''] = argv;
const data = resolve(workspaceRoot, process.env['NX_WORKSPACE_DATA_DIRECTORY'] ?? '');
const [bin, held, trace, report] = Array.map(['bin', 'held', 'trace.jsonl', 'report.json'] as const, (name) => join(scratch, name));
const sandbox = [workspaceRoot, scratch].map((at) => realpathSync(at));

const under = (folder: string, at: string) => at === folder || at.startsWith(`${folder}${sep}`);
const nearest = (at: string): string => (existsSync(at) ? realpathSync(at) : nearest(dirname(at)));
const isOwned = (at: string) => [workspaceRoot, scratch].some((folder) => under(folder, at)) && sandbox.some((folder) => under(folder, nearest(at))) && !under(data, at) && ![trace, report, held].some((own) => under(own, at));
const shown = (at: string) => (under(workspaceRoot, at) ? relative(workspaceRoot, at) : join('<scratch>', relative(scratch, at)));

// --- [GRAPHS]

const messages = (error: unknown): readonly string[] => (error instanceof ProjectGraphError ? error.getErrors().flatMap(messages) : [Error.isError(error) ? error.message : Formatter.format(error), ...(Predicate.hasProperty(error, 'errors') && Array.isArray(error.errors) ? error.errors.flat().filter(Error.isError).flatMap(messages) : [])]);

const infer = async () => {
    await Trace.renew();
    resetWorkspaceContext();
    const [settled] = await Promise.allSettled([buildProjectGraphAndSourceMapsWithoutDaemon()]);
    const graph = settled.status === 'fulfilled' ? settled.value.projectGraph : settled.reason instanceof ProjectGraphError ? settled.reason.getPartialProjectGraph() : undefined;
    return { graph, stated: { refused: settled.status === 'rejected' ? messages(settled.reason).toSorted() : [], nodes: graph?.nodes, externalNodes: graph?.externalNodes, dependencies: Record.map(graph?.dependencies ?? {}, Array.sort(Order.mapInput(Order.String, Formatter.formatJson))) } };
};

const caches = (folder: string) => readdirSync(folder).filter((name) => name.startsWith(NxWorkspace.slug(NxWorkspace.library.name)) && name.endsWith('.hash'));
const keep = (folder: string) => {
    rmSync(folder, { recursive: true, force: true });
    mkdirSync(folder);
    caches(data).forEach((name) => cpSync(join(data, name), join(folder, name)));
};
const inferFrom = (folder?: string) => {
    readdirSync(data)
        .filter((name) => !/\.db|\.lock$|-digest\.hash$/v.test(name))
        .forEach((name) => rmSync(join(data, name), { recursive: true, force: true }));
    (folder === undefined ? [] : caches(folder)).forEach((name) => cpSync(join(folder ?? '', name), join(data, name)));
    return infer();
};

const entries = (folder: string) =>
    new Map(
        caches(folder).flatMap((name) =>
            Option.toArray(decodeCache(readFileSync(join(folder, name), 'utf-8'))).flatMap((cache) => Record.values(cache.entries).flatMap(({ code, nodes }) => nodes.map((node) => [`${name}:${node.file}`, { ...node, stamp: `${code}:${node.stamp}` }] as const))),
        ),
    );
const inferredAgain = (before: ReturnType<typeof entries>) => [...entries(data)].filter(([key, { stamp }]) => before.get(key)?.stamp !== stamp).map(([key]) => key);

const External = Schema.Struct({ externalDependencies: Schema.Array(Schema.String) });
const hashed = async (graph: ProjectGraph) => {
    const inputs = Record.values(graph.nodes).flatMap(({ data: { namedInputs = {}, targets = {} } }) => [...Record.values(namedInputs).flat(), ...Record.values(targets).flatMap(({ inputs: stated = [] }) => stated)]);
    const packages = inputs.filter(Schema.is(External)).flatMap(Struct.get('externalDependencies'));
    const externalNodes = { ...Record.fromIterableWith(packages, (packageName) => [`npm:${packageName}`, { type: 'npm' as const, name: `npm:${packageName}` as const, data: { packageName, version: '1.0.0' } }]), ...graph.externalNodes };
    const complete = { ...graph, externalNodes };
    const tasks = createTaskGraph(complete, {}, Record.keys(graph.nodes), Array.dedupe(Record.values(graph.nodes).flatMap(({ data: { targets = {} } }) => Record.keys(targets))), undefined, {});
    const rows = Record.values(tasks.tasks);
    const { externalReferences } = await getNxWorkspaceFilesFromContext(workspaceRoot, Object.fromEntries(createProjectRootMappings(graph.nodes)), false);
    const values = await new InProcessTaskHasher(complete, readNxJsonFromDisk(workspaceRoot), externalReferences ?? null, {}).hashTasks(rows, tasks, Record.fromIterableWith(rows, ({ id }) => [id, process.env]), workspaceRoot);
    return Record.fromEntries(Array.zipWith(rows, values, ({ id }, { value }) => [id, value] as const));
};
const hashes = (graph: ProjectGraph) => hashed(graph).catch((error: unknown) => ({ unhashed: messages(error) }));

const differences = (left: unknown, right: unknown, at = ''): readonly string[] =>
    isDeepStrictEqual(left, right)
        ? []
        : Predicate.isObjectOrArray(left) && Predicate.isObjectOrArray(right)
          ? Array.dedupe([...Object.keys(left), ...Object.keys(right)]).flatMap((key) => differences(Reflect.get(left, key), Reflect.get(right, key), `${at}/${key}`))
          : [`${at}: ${Formatter.formatJson(left)} in place of ${Formatter.formatJson(right)}`];
const decisions = (left: unknown, right: unknown) => Array.dedupe(differences(left, right).map((stated) => stated.slice(0, stated.indexOf(': ')).replaceAll(/\/\d+(?=\/|$)/gv, '').replace(/^\/(nodes|dependencies|externalNodes)\/.+?(?=\/data|$)/v, '/$1')));

// --- [CHANGES]

const written = (kind: string, at: string, text: string | Uint8Array): Change => {
    const made = Array.unfold(dirname(at), (folder) => (existsSync(folder) ? Option.none() : Option.some([folder, dirname(folder)] as const))).at(-1) ?? at;
    return {
        kind,
        subject: shown(at),
        apply: () => {
            mkdirSync(dirname(at), { recursive: true });
            writeFileSync(at, text, { mode: 0o755 });
        },
        undo: () => rmSync(made, { recursive: true }),
    };
};
const moved = (kind: string, at: string, change: () => void, revert: () => void): Change => {
    const aside = join(held, 'aside');
    return {
        kind,
        subject: shown(at),
        apply: () => {
            renameSync(at, aside);
            change();
        },
        undo: () => {
            revert();
            renameSync(aside, at);
        },
    };
};
const variable = (kind: string, name: string, value: string | undefined): Change => {
    const before = process.env[name];
    const set = (held: string | undefined) => (held === undefined ? Reflect.deleteProperty(process.env, name) : Reflect.set(process.env, name, held));
    return { kind, subject: name, apply: () => set(value), undo: () => set(before) };
};
const omitted = (value: unknown, at = ''): readonly (readonly [path: string, value: unknown])[] =>
    Array.isArray(value)
        ? value.flatMap((each: unknown, index) => [[`${at}[${index}]`, value.toSpliced(index, 1)] as const, ...omitted(each, `${at}[${index}]`).map(([path, held]) => [path, value.with(index, held)] as const)])
        : Predicate.isReadonlyObject(value)
          ? Object.entries(value).flatMap(([key, each]) => [[`${at}.${key}`, Struct.omit(value, [key])] as const, ...omitted(each, `${at}.${key}`).map(([path, held]) => [path, { ...value, [key]: held }] as const)])
          : [];
const parseJson = Option.liftThrowable((text: string): unknown => JSON.parse(text));
const dropped = (text: string) =>
    Option.match(parseJson(text), {
        onSome: (value) => omitted(value).map(([path, held]) => [path, Formatter.formatJson(held)] as const),
        onNone: () => {
            const lines = text.split('\n');
            return lines.flatMap((line, index) => (line.trim() === '' ? [] : [[line.trim(), lines.toSpliced(index, 1).join('\n')] as const]));
        },
    });
const fileChanges = (at: string): readonly Change[] => {
    const text = readFileSync(at, 'utf-8');
    const suffix = extname(at) || basename(at);
    const renamed = join(dirname(at), `renamed${suffix}`);
    const replaced = (kind: string, content: string) =>
        moved(
            kind,
            at,
            () => writeFileSync(at, content),
            () => rmSync(at),
        );
    return [
        replaced('extended', `${text}\n`),
        replaced('emptied', ''),
        ...dropped(text).map(([part, content]) => Struct.evolve(replaced('dropped', content), { subject: (file) => `${file} ${part}` })),
        moved('removed', at, Function.constVoid, Function.constVoid),
        moved(
            'renamed',
            at,
            () => cpSync(join(held, 'aside'), renamed),
            () => rmSync(renamed),
        ),
        written('added beside', join(dirname(at), `added${suffix}`), text),
        written('added in a folder beside', join(dirname(at), 'added', basename(at)), text),
    ];
};
const matching = (pattern: string) => {
    const at = pattern
        .replaceAll(/\{(?<first>[^,\}]*)[^\}]*\}/gv, '$<first>')
        .replaceAll('**', 'added')
        .replaceAll(/(?<!\\)[*?]/gv, 'added')
        .replaceAll(/\\(?=.)/gv, '');
    return posix.matchesGlob(at, pattern) ? [join(workspaceRoot, at)] : [];
};

const applied = async <A>(changes: readonly Change[], run: () => Promise<A>) => {
    changes.forEach(({ apply }) => apply());
    const [settled] = await Promise.allSettled([run()]);
    changes.toReversed().forEach(({ undo }) => undo());
    return settled.status === 'fulfilled' ? settled.value : Promise.reject(settled.reason);
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const started = performance.now();
const patterns = new Set<string>();
(['glob', 'multiGlob', 'hashFilesMatchingGlob', 'hashFilesMatchingGlobs'] as const).forEach((name) => {
    const native: unknown = Reflect.get(WorkspaceContext.prototype, name);
    Object.assign(WorkspaceContext.prototype, {
        [name](this: WorkspaceContext, ...args: readonly unknown[]) {
            Array.ensure(args[0]).flat().filter(Predicate.isString).forEach((pattern) => patterns.add(pattern));
            return Predicate.isFunction(native) ? Reflect.apply(native, this, args) : undefined;
        },
    });
});
[data, bin].forEach((folder) => mkdirSync(folder, { recursive: true }));
const base = await inferFrom();
keep(held);
const kept = entries(held);
const events = decodeEvents(readFileSync(trace, 'utf-8').trimEnd().split('\n'));
Trace.recording = false;
process.env['GRAPH_TRACE'] = devNull;

const isBase = ({ stated }: typeof base) => isDeepStrictEqual(stated, base.stated);
const isolated = async (changes: readonly Change[]): Promise<readonly Change[]> =>
    changes.length === 0 || isBase(await applied(changes, () => inferFrom())) ? [] : changes.length === 1 ? changes : [...(await isolated(changes.slice(0, changes.length / 2))), ...(await isolated(changes.slice(changes.length / 2)))];

const paths = Array.dedupe(events.filter(({ kind }) => !['variable', 'load'].includes(kind) && !PROCESSES.has(kind)).flatMap(({ what }) => (isAbsolute(what) ? [resolve(what)] : []))).filter(isOwned);
const listed = readdirSync(workspaceRoot, { recursive: true, withFileTypes: true }).flatMap((entry) => (entry.isFile() ? [join(entry.parentPath, entry.name)] : []));
const files = Array.dedupe([...listed, ...paths.filter((at) => statSync(at, { throwIfNoEntry: false })?.isFile())]).filter((at) => isOwned(at) && !at.split(sep).includes('node_modules'));
const missing = Array.dedupe([...paths, ...[...patterns].flatMap(matching).filter(isOwned)]).filter((at) => !existsSync(at));
const absent = missing.filter((at) => !missing.some((nested) => nested !== at && under(at, nested)));
const mentioned = [...events.filter(({ kind }) => kind === 'load').map(({ what }) => new URL(what)), ...files].flatMap((at) => readFileSync(at, 'utf-8').match(NAME) ?? []);
const names = Array.dedupe([...events.filter(({ kind }) => kind === 'variable').map(({ what }) => what), ...mentioned, ...Record.keys({ ...process.env })]).filter((name) => !HARNESS.test(name) || !(name in process.env));
const [set, unset] = Array.partition(names, (name) => (process.env[name] === undefined ? Result.fail(name) : Result.succeed(name)));
const tools = Array.dedupe(events.filter(({ kind }) => PROCESSES.has(kind)).map(({ what }) => basename(what)));

const changes: readonly Change[] = [
    ...files.flatMap(fileChanges),
    ...(await isolated(absent.map((at) => written('created', at, extname(at) === '.json' ? '{}' : '')))),
    ...set.flatMap((name) => [variable('set apart', name, OTHER), variable('unset', name, undefined)]),
    ...(await isolated(unset.map((name) => variable('set', name, OTHER)))),
    ...tools.flatMap((name) => {
        const at = join(bin, name);
        const failing = '#!/bin/sh\nexit 3\n';
        return existsSync(at)
            ? [
                  moved('removed tool', at, Function.constVoid, Function.constVoid),
                  moved(
                      'failing tool',
                      at,
                      () => writeFileSync(at, failing, { mode: 0o755 }),
                      () => rmSync(at),
                  ),
              ]
            : [written('failing tool', at, failing)];
    }),
    written('unread file', join(workspaceRoot, 'unread', 'unread.txt'), 'unread\n'),
    variable('unread variable', 'UNREAD_BY_ANY_PLUGIN', 'unread'),
];

const compared = async (cached: typeof base, oracle: typeof base) => {
    const stale = differences(cached.stated, oracle.stated);
    return stale.length > 0 || cached.graph === undefined || oracle.graph === undefined ? stale : differences(await hashes(cached.graph), await hashes(oracle.graph));
};
const turned = join(scratch, 'turned');
const rows = await Array.reduce(
    changes,
    Promise.resolve(Array.empty<(typeof InferenceReport.Encoded.rows)[number]>()),
    async (previous, change) => {
        const done = await previous;
        const { oracle, ...onward } = await applied([change], async () => {
            const cold = await inferFrom();
            keep(turned);
            const warm = await inferFrom(held);
            const again = inferredAgain(kept);
            const [file = ''] = change.subject.split(' ');
            const forced = again.flatMap((key) => Array.fromNullishOr(kept.get(key)).flatMap(({ sources, listings }) => [...sources, ...listings].filter((pattern) => posix.matchesGlob(file, pattern))));
            return { oracle: cold, again: again.length, forced: Array.dedupe(forced), stale: isBase(cold) ? differences(warm.stated, cold.stated) : await compared(warm, cold) };
        });
        const back = isBase(oracle) ? [] : await inferFrom(turned).then((reverted) => compared(reverted, base));
        return [...done, { ...Struct.pick(change, ['kind', 'subject']), ...onward, decisions: decisions(base.stated, oracle.stated), back }];
    },
);
writeFileSync(report, Schema.encodeSync(Schema.fromJsonString(InferenceReport))({ projects: Record.keys(base.graph?.nodes ?? {}), refused: base.stated.refused, entries: kept.size, stable: isBase(await inferFrom()), seconds: (performance.now() - started) / 1000, rows }));
process.exit(0);
