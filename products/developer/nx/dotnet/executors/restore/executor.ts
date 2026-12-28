import { join, posix, resolve } from 'node:path';
import process from 'node:process';
import type { ExecutorContext } from '@nx/devkit';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Formatter, Option, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import type { Xml } from 'effect/encoding';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [VALUES] --------------------------------------------------------------------------

const RESTORE = `${NxWorkspace.readPackageManifest(import.meta.url).name}:restore`;
const SOLUTIONS: ReadonlySet<string> = new Set(['.sln', '.slnx']);

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    project: Schema.NonEmptyString.annotate({ description: 'Project or solution file, relative to the workspace root' }),
    configuration: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'MSBuild configuration to restore in' }),
    workloads: Schema.optionalKey(Schema.Struct({ ids: Schema.NonEmptyArray(Schema.NonEmptyString), ...Struct.Record(['sources', 'pins'], Schema.Array(Schema.NonEmptyString)) })).annotate({
        description: 'Workloads the projects need, the feeds holding their packs, and the files pinning their manifests, relative to the workspace root',
    }),
}).annotate({ description: 'Restores the NuGet packages of the batched projects and of every project they reference in one run, writing their lock files outside CI, after installing the workloads they state once per SDK and pin' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSubject = Schema.decodeUnknownOption(Options);
const decodeRestored = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.String)));

const writeSolution = Effect.fnUntraced(function* (directory: string, projects: readonly { readonly path: string; readonly requires?: readonly string[]; readonly buildConfiguration?: { readonly configuration: string; readonly platform?: string } | undefined; readonly isBuilt?: boolean }[]) {
    const file = join(directory, 'batch.slnx');
    const element = (name: string, attributes: Record.ReadonlyRecord<string, string>, children: readonly Xml.Element[] = []): Xml.Element => ({ name, attributes, children });
    const rule = (name: string, Project: string) => element(name, { Solution: '*|*', Project });
    const text = yield* MsbuildAnalyzer.encodeXml(
        element('Solution', {}, [
            ...Array.match(Array.dedupe(projects.flatMap(({ buildConfiguration }) => Array.fromNullishOr(buildConfiguration?.configuration))), {
                onEmpty: Array.empty<Xml.Element>,
                onNonEmpty: (names) => [
                    element(
                        'Configurations',
                        {},
                        names.map((Name) => element('BuildType', { Name })),
                    ),
                ],
            }),
            ...projects.map(({ path, requires = [], buildConfiguration, isBuilt = true }) =>
                element('Project', { Path: path }, [
                    ...requires.map((Project) => element('BuildDependency', { Project })),
                    ...Array.fromNullishOr(buildConfiguration).flatMap(({ configuration, platform }) => [rule('BuildType', configuration), ...Array.fromNullishOr(platform).map((name) => rule('Platform', name))]),
                    ...(isBuilt ? [] : [rule('Build', 'false')]),
                ]),
            ),
        ]),
    );
    yield* FileSystem.FileSystem.use((fs) => fs.writeFileString(file, text));
    return file;
});

const prepare = Effect.fnUntraced(function* ({ root, projectGraph, projectName, configurationName, taskGraph }: ExecutorContext, words?: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const directory = NxWorkspace.dataDirectory(root, 'msbuild');
    const record = join(directory, 'restored.json');
    yield* NxRuntime.lock(`${record}.lock`);
    const sdk = yield* MsbuildAnalyzer.sdkVersion(root);
    const restored = Option.getOrElse(Option.flatMap(yield* NxWorkspace.readOptional(record), decodeRestored), Record.empty<string, string>);
    const planned = Record.values(taskGraph?.tasks ?? {}).map(Struct.get('target'));
    const own = projectName === undefined ? planned : [{ project: projectName, configuration: configurationName }];
    const find = (targets: readonly { readonly project: string; readonly configuration?: string | undefined }[]) =>
        Record.fromEntries(
            targets.flatMap(({ project, configuration = '' }) =>
                Record.values(projectGraph.nodes[project]?.data.targets ?? {})
                    .filter((target) => target.executor === RESTORE)
                    .flatMap(({ options, configurations, inputs = [] }) => Option.toArray(decodeSubject({ ...options, ...configurations?.[configuration] })).map((subject) => [Formatter.formatJson(subject), { subject, inputs }] as const)),
            ),
        );
    const read = (rows: ReturnType<typeof find>) => {
        const hashes = new Map<string, string | null>();
        return Record.map(rows, ({ inputs }) => {
            const files = inputs.filter(Predicate.isString).map((input) => [input, hashes.getOrInsertComputed(input, () => hashFile(resolve(root, input.replace('{workspaceRoot}/', '').replaceAll('\\', ''))))]);
            const environment = inputs.flatMap((input) => (!Predicate.isString(input) && 'env' in input ? [[input.env, process.env[input.env]]] : []));
            return hashObject([sdk, files, environment]);
        });
    };
    const pending = (rows: ReturnType<typeof find>) => {
        const states = read(rows);
        const requests = Record.map(rows, ({ subject, inputs }, key) => ({ subject: { ...subject, changed: restored[key] !== states[key] }, inputs }));
        return Record.filter(requests, ({ subject }) => words !== undefined || subject.changed);
    };
    const stale = pending(find(own));
    const rows = Record.isEmptyRecord(stale) || words !== undefined ? stale : pending(find([...own, ...planned]));
    const needed = Array.flatMapNullishOr(Record.values(rows), ({ subject }) => subject.workloads);
    const workloads = { ids: Array.dedupe(needed.flatMap(Struct.get('ids'))), sources: Array.dedupe(needed.flatMap(Struct.get('sources'))), pins: Array.dedupe(needed.flatMap(Struct.get('pins'))) };
    const installed = Formatter.formatJson(workloads);
    const pinned = hashObject([sdk, workloads.pins.map((file) => hashFile(resolve(root, file)))]);
    const installs = workloads.ids.length > 0 && (words !== undefined || restored[installed] !== pinned);
    yield* installs
        ? Effect.scoped(
              Effect.flatMap(fs.makeTempDirectoryScoped(), (TMPDIR) =>
                  runProcess(['dotnet', 'workload', 'install', ...workloads.ids, ...workloads.pins.flatMap((file) => ['--from-rollback-file', file]), ...workloads.sources.flatMap((source) => ['--source', source])], { cwd: root, env: { ...MsbuildAnalyzer.environment, TMPDIR }, stdout: 'inherit', stderr: 'inherit' }),
              ),
          )
        : Effect.void;
    yield* Effect.forEach(
        Record.values(Array.groupBy(Record.values(rows).map(Struct.get('subject')), ({ project, configuration = '', changed }) => Formatter.formatJson([configuration, SOLUTIONS.has(posix.extname(project)) ? project : '', changed]))),
        Effect.fnUntraced(function* (group) {
            const [{ project, configuration, changed }] = group;
            const files = Array.map(group, (subject) => resolve(root, subject.project));
            const subject =
                files.length === 1
                    ? files[0]
                    : yield* Effect.flatMap(fs.makeTempDirectoryScoped({ directory }), (folder) =>
                          writeSolution(
                              folder,
                              files.map((path) => ({ path, buildConfiguration: UndefinedOr.map(configuration, (name) => ({ configuration: name })) })),
                          ),
                      );
            yield* runProcess(['dotnet', 'restore', subject, ...(changed ? ['--force'] : []), ...(configuration === undefined ? [] : [`-p:Configuration=${configuration}`]), ...(words ?? [])], {
                cwd: resolve(root, SOLUTIONS.has(posix.extname(project)) ? posix.dirname(project) : '.'),
                env: MsbuildAnalyzer.environment,
                stdout: 'inherit',
                stderr: 'inherit',
            });
        }, Effect.scoped),
        { discard: true },
    );
    yield* Record.isEmptyRecord(rows) ? Effect.void : fs.writeFileString(record, Formatter.formatJson({ ...restored, ...read(rows), ...(installs && { [installed]: pinned }) }));
}, NxRuntime.provide);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const restoreExecutor = Object.assign(
    executor.batch(Options, (tasks, context) => Stream.fromIterable(tasks.map(({ id }) => ({ task: id, result: { success: true, terminalOutput: '' } }))).pipe(Stream.onStart(prepare(context, tasks[0]?.options.__unparsed__ ?? [])))),
    { prepare, writeSolution },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { restoreExecutor };
