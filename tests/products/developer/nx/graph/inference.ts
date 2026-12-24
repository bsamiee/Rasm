import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { basename, dirname, extname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import process, { argv } from 'node:process';
import { isDeepStrictEqual } from 'node:util';
import { type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext } from '@nx/devkit/internal';
import { Array, Formatter, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InProcessTaskHasher } from 'nx/src/hasher/task-hasher';
import { ProjectGraphError } from 'nx/src/project-graph/error-types';
import { buildProjectGraphAndSourceMapsWithoutDaemon } from 'nx/src/project-graph/project-graph';
import { createProjectRootMappings } from 'nx/src/project-graph/utils/find-project-for-path';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';
import { InferenceReport } from '#/inference-report';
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
const decodeCache = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Struct({ code: Schema.String, nodes: Schema.Array(Schema.Struct({ file: Schema.String, stamp: Schema.String })) })) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const [, , scratch = ''] = argv;
const data = resolve(workspaceRoot, process.env['NX_WORKSPACE_DATA_DIRECTORY'] ?? '');
const [bin, held, trace, report] = Array.map(['bin', 'held', 'trace.jsonl', 'report.json'] as const, (name) => join(scratch, name));
const sandbox = [workspaceRoot, scratch].map((at) => realpathSync(at));

const under = (folder: string, at: string) => at === folder || at.startsWith(`${folder}${sep}`);
const nearest = (at: string): string => (existsSync(at) ? realpathSync(at) : nearest(dirname(at)));
const isOwned = (at: string) => sandbox.some((folder) => under(folder, nearest(at))) && !under(data, at) && ![trace, report, held].some((own) => under(own, at));
const shown = (at: string) => (under(workspaceRoot, at) ? relative(workspaceRoot, at) : join('<scratch>', relative(scratch, at)));

// --- [GRAPHS]

const messages = (error: unknown): readonly string[] => (error instanceof ProjectGraphError ? error.getErrors().flatMap(messages) : [Error.isError(error) ? error.message : Formatter.format(error), ...(Predicate.hasProperty(error, 'errors') && Array.isArray(error.errors) ? error.errors.flat().filter(Error.isError).flatMap(messages) : [])]);

const infer = async () => {
    resetWorkspaceContext();
    const [settled] = await Promise.allSettled([buildProjectGraphAndSourceMapsWithoutDaemon()]);
    const graph = settled.status === 'fulfilled' ? settled.value.projectGraph : settled.reason instanceof ProjectGraphError ? settled.reason.getPartialProjectGraph() : undefined;
    return { graph, stated: { refused: settled.status === 'rejected' ? messages(settled.reason).toSorted() : [], nodes: graph?.nodes, externalNodes: graph?.externalNodes, dependencies: Record.map(graph?.dependencies ?? {}, Array.sort(Order.mapInput(Order.String, Formatter.formatJson))) } };
};

const caches = (folder: string) => readdirSync(folder).filter((name) => !/\.db|\.lock$/v.test(name));
const forget = () => caches(data).forEach((name) => rmSync(join(data, name), { recursive: true, force: true }));
const cold = () => {
    forget();
    return infer();
};
const warm = () => {
    forget();
    caches(held).forEach((name) => cpSync(join(held, name), join(data, name), { recursive: true }));
    return infer();
};

const entries = (folder: string) =>
    new Map(
        caches(folder).flatMap((name) =>
            Option.toArray(name.endsWith('.hash') ? decodeCache(readFileSync(join(folder, name), 'utf-8')) : Option.none()).flatMap((cache) => Record.values(cache.entries).flatMap(({ code, nodes }) => nodes.map(({ file, stamp }) => [`${name}:${file}`, `${code}:${stamp}`] as const))),
        ),
    );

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
          : [`${at}: warm ${Formatter.formatJson(left)} cold ${Formatter.formatJson(right)}`];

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
const fileChanges = (at: string): readonly Change[] => {
    const text = readFileSync(at);
    const suffix = extname(at) || basename(at);
    const renamed = join(dirname(at), `renamed${suffix}`);
    const replaced = (kind: string, content: string | Uint8Array) => moved(kind, at, () => writeFileSync(at, content), () => rmSync(at));
    return [
        replaced('extended', Buffer.concat([text, Buffer.from('\n')])),
        replaced('emptied', ''),
        moved('removed', at, () => undefined, () => undefined),
        moved('renamed', at, () => cpSync(join(held, 'aside'), renamed), () => rmSync(renamed)),
        written('added beside', join(dirname(at), `added${suffix}`), text),
        written('added in a folder beside', join(dirname(at), 'added', basename(at)), text),
    ];
};

const applied = async <A>(changes: readonly Change[], run: () => Promise<A>) => {
    changes.forEach(({ apply }) => apply());
    const [settled] = await Promise.allSettled([run()]);
    changes.toReversed().forEach(({ undo }) => undo());
    return settled.status === 'fulfilled' ? settled.value : Promise.reject(settled.reason);
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const started = performance.now();
[data, bin, held].forEach((folder) => mkdirSync(folder, { recursive: true }));
const base = await cold();
caches(data).forEach((name) => cpSync(join(data, name), join(held, name), { recursive: true }));
const kept = entries(held);
const events = decodeEvents(readFileSync(trace, 'utf-8').trimEnd().split('\n'));

const isolated = async (changes: readonly Change[]): Promise<readonly Change[]> =>
    changes.length === 0 || isDeepStrictEqual((await applied(changes, cold)).stated, base.stated) ? [] : changes.length === 1 ? changes : [...(await isolated(changes.slice(0, changes.length / 2))), ...(await isolated(changes.slice(changes.length / 2)))];

const paths = Array.dedupe(events.filter(({ kind }) => !['variable', 'load'].includes(kind) && !PROCESSES.has(kind)).flatMap(({ what }) => (isAbsolute(what) ? [resolve(what)] : []))).filter(isOwned);
const listed = readdirSync(workspaceRoot, { recursive: true, withFileTypes: true }).flatMap((entry) => (entry.isFile() ? [join(entry.parentPath, entry.name)] : []));
const files = Array.dedupe([...listed, ...paths.filter((at) => statSync(at, { throwIfNoEntry: false })?.isFile())]).filter((at) => isOwned(at) && !at.split(sep).includes('node_modules'));
const absent = paths.filter((at) => !existsSync(at) && !paths.some((nested) => nested !== at && under(at, nested)));
const names = Array.dedupe([...events.filter(({ kind }) => kind === 'variable').map(({ what }) => what), ...[...events.filter(({ kind }) => kind === 'load').map(({ what }) => new URL(what)), ...files].flatMap((at) => readFileSync(at, 'utf-8').match(NAME) ?? [])]).filter((name) => !HARNESS.test(name) || !(name in process.env));
const [set, unset] = Array.partition(Array.dedupe([...names, ...Record.keys({ ...process.env }).filter((name) => !HARNESS.test(name))]), (name) => (process.env[name] === undefined ? Result.fail(name) : Result.succeed(name)));
const tools = Array.dedupe(events.filter(({ kind }) => PROCESSES.has(kind)).map(({ what }) => basename(what)));

const changes: readonly Change[] = [
    ...files.flatMap(fileChanges),
    ...(await isolated(absent.map((at) => written('created', at, extname(at) === '.json' ? '{}' : '')))),
    ...set.flatMap((name) => [variable('set apart', name, OTHER), variable('unset', name, undefined)]),
    ...(await isolated(unset.map((name) => variable('set', name, OTHER)))),
    ...tools.map((name) => (existsSync(join(bin, name)) ? moved('failing tool', join(bin, name), () => writeFileSync(join(bin, name), '#!/bin/sh\nexit 3\n', { mode: 0o755 }), () => rmSync(join(bin, name))) : written('failing tool', join(bin, name), '#!/bin/sh\nexit 3\n'))),
    written('unread file', join(workspaceRoot, 'unread', 'unread.txt'), 'unread\n'),
    variable('unread variable', 'UNREAD_BY_ANY_PLUGIN', 'unread'),
];

const rows = await Array.reduce(
    changes,
    Promise.resolve(Array.empty<typeof InferenceReport.Encoded.rows[number]>()),
    async (previous, change) => {
        const done = await previous;
        const row = await applied([change], async () => {
            const oracle = await cold();
            const inferred = await warm();
            const again = [...entries(data)].filter(([key, stamp]) => kept.get(key) !== stamp).length;
            const stale = differences(inferred.stated, oracle.stated);
            const unequal = stale.length === 0 && oracle.graph !== undefined && inferred.graph !== undefined && !isDeepStrictEqual(oracle.stated, base.stated) ? differences(await hashes(inferred.graph), await hashes(oracle.graph)) : [];
            return { ...Struct.pick(change, ['kind', 'subject']), changed: !isDeepStrictEqual(oracle.stated, base.stated), again, stale: [...stale, ...unequal] };
        });
        return [...done, row];
    },
);
writeFileSync(report, Schema.encodeSync(Schema.fromJsonString(InferenceReport))({ projects: Record.keys(base.graph?.nodes ?? {}), refused: base.stated.refused, entries: kept.size, stable: isDeepStrictEqual((await cold()).stated, base.stated), seconds: (performance.now() - started) / 1000, rows }));
process.exit(0);
