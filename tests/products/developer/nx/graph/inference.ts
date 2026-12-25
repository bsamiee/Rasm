import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { devNull } from 'node:os';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import process, { argv } from 'node:process';
import { isDeepStrictEqual } from 'node:util';
import { type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { readNxJsonFromDisk, resetWorkspaceContext } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Formatter, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { InProcessTaskHasher } from 'nx/src/hasher/task-hasher';
import { WorkspaceContext } from 'nx/src/native';
import { ProjectGraphError } from 'nx/src/project-graph/error-types';
import { buildProjectGraphAndSourceMapsWithoutDaemon } from 'nx/src/project-graph/project-graph';
import { createProjectRootMappings } from 'nx/src/project-graph/utils/find-project-for-path';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getAllFileDataInContext, getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';
import { InferenceReport } from '#/inference-report';
import { Separators } from '#/separators';
import { Trace } from '#/trace';
import { TraceEvent } from '#/trace-event';

// --- [VALUES] --------------------------------------------------------------------------

const FAILING = '#!/bin/sh\nexit 3\n';
const HARNESS = /^(?:GRAPH|NODE|NX)_/v;
const NAME = /\b[A-Z][\dA-Z]*(?:_[\dA-Z]+)+\b/gv;
const PROCESSES = new Set(['spawn', 'spawnSync', 'execFile', 'execFileSync']);

// --- [TYPES] ---------------------------------------------------------------------------

interface Change {
    readonly kind: string;
    readonly subject: string;
    readonly apply: () => void;
    readonly undo: () => void;
}

const Group = Schema.Struct({ environment: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ ignoreCase: Schema.String })])), nodes: Schema.Array(Schema.Struct({ file: Schema.String, ...Struct.Record(['sources', 'listings', 'installed'], Schema.Array(Schema.String)) })) });
const decodeCache = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Struct({ groups: Schema.Array(Group) })) })));
const decodeEvents = Schema.decodeSync(Schema.Array(TraceEvent));
const isExternal = Schema.is(Schema.Struct({ externalDependencies: Schema.Array(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const scratch = argv[2] ?? '';
const data = NxWorkspace.dataDirectory(workspaceRoot);
const { bin, held, turned, trace, report } = Record.map({ bin: 'bin', held: 'held', turned: 'turned', trace: 'trace.jsonl', report: 'report.json' }, (name) => join(scratch, name));
const roots = [workspaceRoot, scratch].map((at) => ({ at, real: realpathSync(at) }));

const under = (folder: string, at: string) => at === folder || at.startsWith(`${folder}${sep}`);
const folders = new Map<string, string>();
const realFolder = (at: string): string => folders.getOrInsertComputed(at, () => (existsSync(at) ? realpathSync(at) : realFolder(dirname(at))));
const isOwned = (at: string) => roots.some((root) => under(root.at, at)) && roots.some(({ real }) => under(real, realFolder(dirname(at)))) && ![data, trace, report, held].some((own) => under(own, at));

// --- [GRAPHS]

const caches = (folder: string) => readdirSync(folder).filter((name) => name.startsWith(NxWorkspace.slug(NxWorkspace.ownManifest.name)) && name.endsWith('.hash'));
const keep = (folder: string) => {
    rmSync(folder, { recursive: true, force: true });
    mkdirSync(folder);
    caches(data).forEach((name) => {
        cpSync(join(data, name), join(folder, name));
    });
};
const messages = (error: unknown): readonly string[] => {
    const nested: readonly unknown[] = error instanceof ProjectGraphError ? error.getErrors() : [Predicate.hasProperty(error, 'errors') ? error.errors : []].flat().flat();
    return [Error.isError(error) ? error.message : Formatter.format(error), ...nested.filter(Error.isError).flatMap(messages)];
};
const inferFrom = async (folder?: string) => {
    readdirSync(data)
        .filter((name) => !/\.db|\.lock$|-(?:digest|installed)\.hash$/v.test(name))
        .forEach((name) => {
            rmSync(join(data, name), { recursive: true, force: true });
        });
    Array.fromNullishOr(folder).forEach((from) => {
        cpSync(from, data, { recursive: true });
    });
    resetWorkspaceContext();
    const [settled] = await Promise.allSettled([buildProjectGraphAndSourceMapsWithoutDaemon()]);
    const refused = settled.status === 'rejected' ? messages(settled.reason) : [];
    const graph = settled.status === 'fulfilled' ? settled.value.projectGraph : null;
    return { graph, refused, stated: graph === null ? 'refused' : { ...graph, dependencies: Record.map(graph.dependencies, Array.sort(Order.mapInput(Order.String, Formatter.formatJson))) } };
};

const hashes = async ({ nodes, externalNodes, ...graph }: ProjectGraph) => {
    const projects = Record.values(nodes).map(Struct.get('data'));
    const packages = projects
        .flatMap(({ namedInputs = {}, targets = {} }) => [...Record.values(namedInputs), ...Record.values(targets).map(({ inputs = [] }) => inputs)])
        .flat()
        .filter(isExternal);
    const complete: ProjectGraph = { ...graph, nodes, externalNodes: { ...Record.fromIterableWith(packages.flatMap(Struct.get('externalDependencies')), (packageName) => [`npm:${packageName}`, { type: 'npm', name: `npm:${packageName}`, data: { packageName, version: '1.0.0' } }]), ...externalNodes } };
    const targets = Array.dedupe(projects.flatMap(({ targets: stated = {} }) => Record.keys(stated)));
    const { externalReferences } = await getNxWorkspaceFilesFromContext(workspaceRoot, Object.fromEntries(createProjectRootMappings(nodes)), false);
    return Promise.resolve()
        .then(async () => {
            const tasks = createTaskGraph(complete, {}, Record.keys(nodes), targets, undefined, {});
            const rows = Record.values(tasks.tasks);
            const values = await new InProcessTaskHasher(complete, readNxJsonFromDisk(workspaceRoot), externalReferences ?? null, {}).hashTasks(
                rows,
                tasks,
                Record.fromIterableWith(rows, ({ id }) => [id, process.env]),
                workspaceRoot,
            );
            return Record.fromEntries(Array.zipWith(rows, values, ({ id }, { value }) => [id, value] as const));
        })
        .catch((error: unknown) => ({ unhashed: messages(error) }));
};

const differences = (left: unknown, right: unknown, at = ''): readonly string[] => {
    const nested =
        Predicate.isObjectOrArray(left) && Predicate.isObjectOrArray(right) ? Array.dedupe([...Object.keys(left), ...Object.keys(right)]).flatMap((key) => differences(Reflect.get(left, key), Reflect.get(right, key), `${at}/${key}`)) : [`${at}: ${Formatter.formatJson(left)} in place of ${Formatter.formatJson(right)}`];
    return isDeepStrictEqual(left, right) ? [] : nested;
};

// --- [CHANGES]

const subject = (at: string) => (under(workspaceRoot, at) ? relative(workspaceRoot, at) : join('<scratch>', relative(scratch, at)));
const written = (kind: string, at: string, text: string | Uint8Array): Change => {
    const made = Array.unfold(dirname(at), (folder) => (existsSync(folder) ? Option.none() : Option.some([folder, dirname(folder)] as const))).at(-1) ?? at;
    return {
        kind,
        subject: subject(at),
        apply: () => {
            mkdirSync(dirname(at), { recursive: true });
            writeFileSync(at, text, { mode: 0o755 });
        },
        undo: () => {
            rmSync(made, { recursive: true, force: true });
        },
    };
};
const replaced = (kind: string, at: string, ...texts: readonly string[]): Change => {
    const aside = join(held, 'aside');
    return {
        kind,
        subject: subject(at),
        apply: () => {
            renameSync(at, aside);
            texts.forEach((text) => {
                writeFileSync(at, text, { mode: 0o755 });
            });
        },
        undo: () => {
            renameSync(aside, at);
        },
    };
};
const applied = async <A>(changes: readonly Change[], run: () => Promise<A>) => {
    changes.forEach(({ apply }) => {
        apply();
    });
    return run().finally(() => {
        changes.toReversed().forEach(({ undo }) => {
            undo();
        });
    });
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const patterns = new Set<string>();
(['glob', 'multiGlob', 'hashFilesMatchingGlob', 'hashFilesMatchingGlobs'] as const).forEach((name) => {
    const native: unknown = Reflect.get(WorkspaceContext.prototype, name);
    Object.assign(WorkspaceContext.prototype, {
        [name](this: WorkspaceContext, ...args: readonly unknown[]): unknown {
            [args[0]]
                .flat()
                .flat()
                .filter(Predicate.isString)
                .forEach((pattern) => {
                    patterns.add(pattern);
                });
            return Predicate.isFunction(native) ? Reflect.apply(native, this, args) : undefined;
        },
    });
});
[data, bin].forEach((folder) => {
    mkdirSync(folder, { recursive: true });
});
await inferFrom();
const events = decodeEvents(readFileSync(trace, 'utf-8').trimEnd().split('\n'));
Trace.recording = false;
process.env['GRAPH_TRACE'] = devNull;
const base = await inferFrom();
keep(held);

const isBase = ({ stated }: typeof base) => isDeepStrictEqual(stated, base.stated);
const isolated = async (changes: readonly Change[]): Promise<readonly Change[]> => {
    const half = Math.ceil(changes.length / 2);
    const still = changes.length === 0 || isBase(await applied(changes, () => inferFrom()));
    const parts = still || changes.length === 1 ? [] : [changes.slice(0, half), changes.slice(half)];
    const split = await Array.reduce(parts, Promise.resolve(Array.empty<Change>()), async (found, part) => [...(await found), ...(await isolated(part))]);
    return !still && changes.length === 1 ? changes : split;
};

const answered = caches(held).some((name) => name.endsWith('-answers.hash'));
const inferred = new Set((readNxJsonFromDisk(workspaceRoot).plugins ?? []).map((entry) => `${NxWorkspace.slug(Predicate.isString(entry) ? entry : entry.plugin)}.hash`));
const entries = caches(held)
    .filter((name) => inferred.has(name))
    .flatMap((name) => Record.values(decodeCache(readFileSync(join(held, name), 'utf-8')).entries))
    .flatMap(({ groups }) => groups.flatMap(({ environment, nodes }) => nodes.map((node) => ({ ...node, environment }))));
const inferredFiles = new Set(entries.map(Struct.get('file')));
const isTracked = (matches: (entry: (typeof entries)[number]) => boolean) => entries.length > 0 && entries.every(matches);
const isTrackedFile = ({ kind, subject: at }: Change) => isTracked(({ sources, listings, installed }) => [...sources, ...(kind === 'emptied' ? [] : listings)].some((pattern) => posix.matchesGlob(at, pattern)) || installed.includes(resolve(workspaceRoot, at)));

const recorded = Array.groupBy(events, Struct.get('kind'));
const paths = Array.dedupe(events.filter(({ kind }) => !['variable', 'load'].includes(kind) && !PROCESSES.has(kind)).flatMap(({ what }) => (isAbsolute(what) ? [resolve(what)] : []))).filter(isOwned);
const opened = new Set(events.filter(({ kind }) => /^(?:open|readFile)/v.test(kind)).map(({ what }) => resolve(what)));
const tools = Array.dedupe(events.filter(({ kind }) => PROCESSES.has(kind)).map(({ what }) => basename(what))).map((name) => join(bin, name));
const indexed = await getAllFileDataInContext(workspaceRoot);
const files = Array.dedupe([...indexed.map(({ file }) => join(workspaceRoot, file)), ...paths.filter((at) => statSync(at, { throwIfNoEntry: false })?.isFile())]).filter((at) => isOwned(at) && !at.split(sep).includes('node_modules'));
const missing = Array.dedupe([
    ...paths,
    ...[...patterns]
        .flatMap((pattern) => {
            const at = pattern
                .replaceAll(/\{(?<first>[^,\{\}]*)(?:,[^\{\}]*)?\}/gv, '$<first>')
                .replaceAll('**', 'added')
                .replaceAll(/(?<!\\)[*?]/gv, 'added')
                .replaceAll(/\\(?=.)/gv, '');
            return posix.matchesGlob(at, pattern) ? [join(workspaceRoot, at)] : [];
        })
        .filter(isOwned),
]).filter((at) => !existsSync(at));
const mentioned = [...(recorded['load'] ?? []).map(({ what }) => new URL(what)), ...files].flatMap((at) => readFileSync(at, 'utf-8').match(NAME) ?? []);
const variables = Array.dedupe([...(recorded['variable'] ?? []).map(Struct.get('what')), ...mentioned, ...Record.keys({ ...process.env })])
    .filter((name) => !HARNESS.test(name) && !isTracked(({ environment }) => environment.some((stated) => (Predicate.isString(stated) ? stated === name || (stated.endsWith('*') && name.startsWith(stated.slice(0, -1))) : stated.ignoreCase.toUpperCase() === name.toUpperCase()))))
    .map((name): Change => {
        const before = { ...process.env }[name];
        return {
            kind: 'set',
            subject: name,
            apply: () => {
                process.env[name] = '1000';
            },
            undo: () => {
                Reflect.deleteProperty(process.env, name);
                Object.assign(process.env, before !== undefined && { [name]: before });
            },
        };
    });
const compared = async (cached: typeof base, oracle: typeof base) => {
    const stale = differences(cached.stated, oracle.stated);
    return stale.length > 0 || cached.graph === null || oracle.graph === null || isDeepStrictEqual(cached.graph, oracle.graph) ? stale : differences(await hashes(cached.graph), await hashes(oracle.graph));
};
const rows = await Array.reduce(
    [
        ...files.map((at) => replaced('removed', at)).filter((change) => answered || inferredFiles.has(change.subject) || !isTrackedFile(change)),
        ...files
            .filter((at) => tools.length > 0 || opened.has(at))
            .map((at) => replaced('emptied', at, ''))
            .filter((change) => !isTrackedFile(change)),
        ...(await isolated(
            Array.dedupeWith(
                [
                    ...files.flatMap((at) => [written('added beside', join(dirname(at), `added${extname(at) || basename(at)}`), readFileSync(at)), written('added in a folder beside', join(dirname(at), 'added', basename(at)), readFileSync(at))]),
                    ...missing.filter((at) => !missing.some((nested) => nested !== at && under(at, nested))).map((at) => written('created', at, extname(at) === '.json' ? '{}' : '')),
                ],
                (left, right) => left.subject === right.subject,
            ).filter((change) => !isTrackedFile(change)),
        )),
        ...(await isolated(variables)),
        ...tools.map((at) => (existsSync(at) ? replaced('failing tool', at, FAILING) : written('failing tool', at, FAILING))),
    ],
    Promise.resolve(Array.empty<(typeof InferenceReport.Type.rows)[number]>()),
    async (previous, change) => {
        const done = await previous;
        const { oracle, stale } = await applied([change], async () => {
            const cold = await inferFrom();
            keep(turned);
            return { oracle: cold, stale: isBase(cold) ? [] : await compared(await inferFrom(held), cold) };
        });
        const moved = !isBase(oracle);
        return [...done, { ...Struct.pick(change, ['kind', 'subject']), moved, stale, reverted: moved ? await compared(await inferFrom(turned), base) : [] }];
    },
);
const stable = isBase(await inferFrom());
Separators.windows = true;
const windows = await inferFrom();
writeFileSync(report, Schema.encodeSync(Schema.fromJsonString(InferenceReport))({ refused: base.refused, stable, separated: windows.graph === null ? windows.refused : differences(windows.stated, base.stated), rows }));
