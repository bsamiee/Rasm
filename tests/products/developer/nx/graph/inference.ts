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

const data = NxWorkspace.dataDirectory(workspaceRoot);
const scratch = argv[2] ?? '';
const { bin, baseCache, changed, trace, report } = Record.map({ bin: 'bin', baseCache: 'base', changed: 'changed', trace: 'trace.jsonl', report: 'report.json' }, (name) => join(scratch, name));
const roots = [workspaceRoot, scratch].map((path) => ({ path, real: realpathSync(path) }));

// --- [TYPES] ---------------------------------------------------------------------------

interface Change {
    readonly kind: string;
    readonly subject: string;
    readonly apply: () => void;
    readonly undo: () => void;
}

const Group = Schema.Struct({ environment: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ ignoreCase: Schema.String })])), nodes: Schema.Array(Schema.Struct({ file: Schema.String, ...Struct.Record(['sources', 'listings', 'installed'], Schema.Array(Schema.String)) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCache = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ entries: Schema.Record(Schema.String, Schema.Struct({ groups: Schema.Array(Group) })) })));
const decodeEvents = Schema.decodeSync(Schema.Array(TraceEvent));
const isExternal = Schema.is(Schema.Struct({ externalDependencies: Schema.Array(Schema.String) }));

const isUnder = (folder: string, path: string) => path === folder || path.startsWith(`${folder}${sep}`);
const folders = new Map<string, string>();
const realFolder = (path: string): string => folders.getOrInsertComputed(path, () => (existsSync(path) ? realpathSync(path) : realFolder(dirname(path))));
const isOwned = (path: string) => roots.some((root) => isUnder(root.path, path)) && roots.some(({ real }) => isUnder(real, realFolder(dirname(path)))) && ![data, trace, report, baseCache].some((own) => isUnder(own, path));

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
    const [settlement] = await Promise.allSettled([buildProjectGraphAndSourceMapsWithoutDaemon()]);
    const errors = settlement.status === 'rejected' ? messages(settlement.reason) : [];
    const graph = settlement.status === 'fulfilled' ? settlement.value.projectGraph : null;
    return { graph, errors, comparable: graph === null ? 'refused' : { ...graph, dependencies: Record.map(graph.dependencies, Array.sort(Order.mapInput(Order.String, Formatter.formatJson))) } };
};

const hashes = async ({ nodes, externalNodes, ...graph }: ProjectGraph) => {
    const projects = Record.values(nodes).map(Struct.get('data'));
    const packages = projects
        .flatMap(({ namedInputs = {}, targets = {} }) => [...Record.values(namedInputs), ...Record.values(targets).map(({ inputs = [] }) => inputs)])
        .flat()
        .filter(isExternal);
    const complete: ProjectGraph = { ...graph, nodes, externalNodes: { ...Record.fromIterableWith(packages.flatMap(Struct.get('externalDependencies')), (packageName) => [`npm:${packageName}`, { type: 'npm', name: `npm:${packageName}`, data: { packageName, version: '1.0.0' } }]), ...externalNodes } };
    const targets = Array.dedupe(projects.flatMap(({ targets: projectTargets = {} }) => Record.keys(projectTargets)));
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

const differences = (left: unknown, right: unknown, location = ''): readonly string[] => {
    const nested =
        Predicate.isObjectOrArray(left) && Predicate.isObjectOrArray(right)
            ? Array.dedupe([...Object.keys(left), ...Object.keys(right)]).flatMap((key) => differences(Reflect.get(left, key), Reflect.get(right, key), `${location}/${key}`))
            : [`${location}: ${Formatter.formatJson(left)} in place of ${Formatter.formatJson(right)}`];
    return isDeepStrictEqual(left, right) ? [] : nested;
};

// --- [CHANGES]

const subject = (path: string) => (isUnder(workspaceRoot, path) ? relative(workspaceRoot, path) : join('<scratch>', relative(scratch, path)));

const addFile = (kind: string, path: string, text: string | Uint8Array): Change => {
    const firstCreated = Array.unfold(dirname(path), (folder) => (existsSync(folder) ? Option.none() : Option.some([folder, dirname(folder)] as const))).at(-1) ?? path;
    return {
        kind,
        subject: subject(path),
        apply: () => {
            mkdirSync(dirname(path), { recursive: true });
            writeFileSync(path, text, { mode: 0o755 });
        },
        undo: () => {
            rmSync(firstCreated, { recursive: true, force: true });
        },
    };
};

const replaceFile = (kind: string, path: string, ...texts: readonly string[]): Change => {
    const aside = join(baseCache, 'aside');
    return {
        kind,
        subject: subject(path),
        apply: () => {
            renameSync(path, aside);
            texts.forEach((text) => {
                writeFileSync(path, text, { mode: 0o755 });
            });
        },
        undo: () => {
            renameSync(aside, path);
        },
    };
};

const applyChanges = async <A>(changes: readonly Change[], run: () => Promise<A>) => {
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
keep(baseCache);

const isBase = ({ comparable }: typeof base) => isDeepStrictEqual(comparable, base.comparable);

const bisect = async (changes: readonly Change[]): Promise<readonly Change[]> => {
    const half = Math.ceil(changes.length / 2);
    const still = changes.length === 0 || isBase(await applyChanges(changes, () => inferFrom()));
    const parts = still || changes.length === 1 ? [] : [changes.slice(0, half), changes.slice(half)];
    const split = await Array.reduce(parts, Promise.resolve(Array.empty<Change>()), async (earlier, part) => [...(await earlier), ...(await bisect(part))]);
    return !still && changes.length === 1 ? changes : split;
};

const answered = caches(baseCache).some((name) => name.endsWith('-answers.hash'));
const inferred = new Set((readNxJsonFromDisk(workspaceRoot).plugins ?? []).map((entry) => `${NxWorkspace.slug(Predicate.isString(entry) ? entry : entry.plugin)}.hash`));

const entries = caches(baseCache)
    .filter((name) => inferred.has(name))
    .flatMap((name) => Record.values(decodeCache(readFileSync(join(baseCache, name), 'utf-8')).entries))
    .flatMap(({ groups }) => groups.flatMap(({ environment, nodes }) => nodes.map((node) => ({ ...node, environment }))));

const inferredFiles = new Set(entries.map(Struct.get('file')));
const isTracked = (matches: (entry: (typeof entries)[number]) => boolean) => entries.length > 0 && entries.every(matches);
const isTrackedFile = ({ kind, subject: path }: Change) => isTracked(({ sources, listings, installed }) => [...sources, ...(kind === 'emptied' ? [] : listings)].some((pattern) => posix.matchesGlob(path, pattern)) || installed.includes(resolve(workspaceRoot, path)));

const recorded = Array.groupBy(events, Struct.get('kind'));
const paths = Array.dedupe(events.filter(({ kind }) => !['variable', 'load'].includes(kind) && !PROCESSES.has(kind)).flatMap(({ resource }) => (isAbsolute(resource) ? [resolve(resource)] : []))).filter(isOwned);
const opened = new Set(events.filter(({ kind }) => /^(?:open|readFile)/v.test(kind)).map(({ resource }) => resolve(resource)));
const tools = Array.dedupe(events.filter(({ kind }) => PROCESSES.has(kind)).map(({ resource }) => basename(resource))).map((name) => join(bin, name));
const indexed = await getAllFileDataInContext(workspaceRoot);
const files = Array.dedupe([...indexed.map(({ file }) => join(workspaceRoot, file)), ...paths.filter((path) => statSync(path, { throwIfNoEntry: false })?.isFile())]).filter((path) => isOwned(path) && !path.split(sep).includes('node_modules'));

const missing = Array.dedupe([
    ...paths,
    ...[...patterns]
        .flatMap((pattern) => {
            const path = pattern
                .replaceAll(/\{(?<first>[^,\{\}]*)(?:,[^\{\}]*)?\}/gv, '$<first>')
                .replaceAll('**', 'added')
                .replaceAll(/(?<!\\)[*?]/gv, 'added')
                .replaceAll(/\\(?=.)/gv, '');
            return posix.matchesGlob(path, pattern) ? [join(workspaceRoot, path)] : [];
        })
        .filter(isOwned),
]).filter((path) => !existsSync(path));

const mentioned = [...(recorded['load'] ?? []).map(({ resource }) => new URL(resource)), ...files].flatMap((path) => readFileSync(path, 'utf-8').match(NAME) ?? []);

const variables = Array.dedupe([...(recorded['variable'] ?? []).map(Struct.get('resource')), ...mentioned, ...Record.keys({ ...process.env })])
    .filter((name) => !HARNESS.test(name) && !isTracked(({ environment }) => environment.some((variable) => (Predicate.isString(variable) ? variable === name || (variable.endsWith('*') && name.startsWith(variable.slice(0, -1))) : variable.ignoreCase.toUpperCase() === name.toUpperCase()))))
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
    const stale = differences(cached.comparable, oracle.comparable);
    return stale.length > 0 || cached.graph === null || oracle.graph === null || isDeepStrictEqual(cached.graph, oracle.graph) ? stale : differences(await hashes(cached.graph), await hashes(oracle.graph));
};

const rows = await Array.reduce(
    [
        ...files.map((path) => replaceFile('removed', path)).filter((change) => answered || inferredFiles.has(change.subject) || !isTrackedFile(change)),
        ...files
            .filter((path) => tools.length > 0 || opened.has(path))
            .map((path) => replaceFile('emptied', path, ''))
            .filter((change) => !isTrackedFile(change)),
        ...(await bisect(
            Array.dedupeWith(
                [
                    ...files.flatMap((path) => [addFile('added beside', join(dirname(path), `added${extname(path) || basename(path)}`), readFileSync(path)), addFile('added in a folder beside', join(dirname(path), 'added', basename(path)), readFileSync(path))]),
                    ...missing.filter((path) => !missing.some((nested) => nested !== path && isUnder(path, nested))).map((path) => addFile('created', path, extname(path) === '.json' ? '{}' : '')),
                ],
                (left, right) => left.subject === right.subject,
            ).filter((change) => !isTrackedFile(change)),
        )),
        ...(await bisect(variables)),
        ...tools.map((path) => (existsSync(path) ? replaceFile('failing tool', path, FAILING) : addFile('failing tool', path, FAILING))),
    ],
    Promise.resolve(Array.empty<(typeof InferenceReport.Type.rows)[number]>()),
    async (previous, change) => {
        const done = await previous;
        const { oracle, stale } = await applyChanges([change], async () => {
            const cold = await inferFrom();
            keep(changed);
            return { oracle: cold, stale: isBase(cold) ? [] : await compared(await inferFrom(baseCache), cold) };
        });
        const changesGraph = !isBase(oracle);
        return [...done, { ...Struct.pick(change, ['kind', 'subject']), changesGraph, stale, reverted: changesGraph ? await compared(await inferFrom(changed), base) : [] }];
    },
);

const stable = isBase(await inferFrom());
Separators.windows = true;
const windows = await inferFrom();
writeFileSync(report, Schema.encodeSync(Schema.fromJsonString(InferenceReport))({ errors: base.errors, stable, separated: windows.graph === null ? windows.errors : differences(windows.comparable, base.comparable), rows }));
