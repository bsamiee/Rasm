import { join, posix, resolve } from 'node:path';
import process from 'node:process';
import type { ExecutorContext } from '@nx/devkit';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Formatter, Function, Option, Predicate, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import type { Xml } from 'effect/encoding';
import { MSBuild } from '#/msbuild';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [VALUES] --------------------------------------------------------------------------

const RESTORE = `${NxWorkspace.readPackageManifest(import.meta.url).name}:restore`;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    project: Schema.NonEmptyString.annotate({ description: 'Project or solution file, relative to the workspace root' }),
    configuration: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'MSBuild configuration to restore in' }),
    workloads: Schema.optionalKey(Schema.Struct({ ids: Schema.NonEmptyArray(Schema.NonEmptyString), ...Struct.Record(['sources', 'pins'], Schema.Array(Schema.NonEmptyString)) })).annotate({
        description: 'Workloads the projects need, the feeds holding their packs, and the files pinning their manifests, relative to the workspace root',
    }),
}).annotate({ description: 'Restores the NuGet packages of the batched projects and of every project they reference in one run, writing their lock files outside CI, after installing the workloads they state once per SDK and pin' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const prepare = Effect.fnUntraced(function* ({ root, projectGraph, projectName, configurationName, taskGraph }: ExecutorContext, words?: readonly string[], batch?: readonly { readonly id: string }[]) {
    const fs = yield* FileSystem.FileSystem;
    const directory = NxWorkspace.dataDirectory(root, 'msbuild');
    const record = join(directory, 'restored.json');
    yield* NxRuntime.lock(`${record}.lock`);
    const { version, cli } = yield* MsbuildAnalyzer.sdk(root);
    const restored = Option.getOrElse(Option.flatMap(yield* NxWorkspace.readOptional(record), decodeRestored), Record.empty<string, string>);
    const planned = () =>
        Array.dedupe(
            (projectName !== undefined || batch === undefined
                ? Record.values(taskGraph?.tasks ?? {}).filter(({ target: { project, target, configuration } }) => NxWorkspace.placement(projectGraph.nodes[project]?.data.targets?.[target]?.metadata, configuration).runsOn === 'own')
                : Array.flatMapNullishOr(batch, ({ id }) => taskGraph?.tasks[id])
            ).map(({ target: { project, configuration } }) => ({ project, configuration })),
        );
    const own = projectName === undefined ? planned() : [{ project: projectName, configuration: configurationName }];
    const find = (targets: ReturnType<typeof planned>) =>
        Record.fromEntries(
            targets.flatMap(({ project, configuration = '' }) =>
                Record.values(projectGraph.nodes[project]?.data.targets ?? {})
                    .filter((target) => target.executor === RESTORE)
                    .flatMap(({ options, configurations, inputs = [] }) => Option.toArray(decodeSubject({ ...options, ...configurations?.[configuration] })).map((subject) => [Formatter.formatJson(subject), { subject, inputs }] as const)),
            ),
        );
    const read = (hashes = new Map<string, string | null>()) =>
        Function.memoize((inputs: ReturnType<typeof find>[string]['inputs']) => {
            const files = inputs.filter(Predicate.isString).map((input) => [input, hashes.getOrInsertComputed(input, () => hashFile(resolve(root, input.replace('{workspaceRoot}/', '').replaceAll('\\', ''))))]);
            const environment = inputs.flatMap((input) => (!Predicate.isString(input) && 'env' in input ? [[input.env, process.env[input.env]]] : []));
            return hashObject([version, files, environment]);
        });
    const current = read();
    const pending = (targets: ReturnType<typeof planned>) =>
        Record.filterMap(find(targets), ({ subject, inputs }, key) => {
            const changed = restored[key] !== current(inputs);
            const solution = MSBuild.isSolution(subject.project) ? subject.project : '';
            return words !== undefined || changed ? Result.succeed({ ...subject, changed, solution, inputs }) : Result.failVoid;
        });
    const stale = pending(own);
    const rows = Record.isEmptyRecord(stale) || words !== undefined || projectName === undefined ? stale : { ...stale, ...pending(Array.difference(planned(), own)) };
    const subjects = Record.values(rows);
    const needed = Array.flatMapNullishOr(subjects, Struct.get('workloads'));
    const workloads = { ids: Array.dedupe(needed.flatMap(Struct.get('ids'))), sources: Array.dedupe(needed.flatMap(Struct.get('sources'))), pins: Array.dedupe(needed.flatMap(Struct.get('pins'))) };
    const installed = Formatter.formatJson(workloads);
    const pinned = hashObject([version, workloads.pins.map((file) => hashFile(resolve(root, file)))]);
    const installs = workloads.ids.length > 0 && (words !== undefined || restored[installed] !== pinned);
    yield* installs
        ? Effect.scoped(
              Effect.flatMap(fs.makeTempDirectoryScoped(), (TMPDIR) =>
                  runProcess([...cli, 'workload', 'install', ...workloads.ids, ...workloads.pins.flatMap((file) => ['--from-rollback-file', file]), ...workloads.sources.flatMap((source) => ['--source', source])], { cwd: root, env: { ...MsbuildAnalyzer.environment, TMPDIR }, stdout: 'inherit', stderr: 'inherit' }),
              ),
          )
        : Effect.void;
    yield* Effect.forEach(
        Record.values(Array.groupBy(subjects, ({ solution, configuration = '', changed }) => Formatter.formatJson([configuration, solution, changed]))),
        Effect.fnUntraced(function* (group) {
            const [{ solution, configuration, changed }] = group;
            const files = Array.map(group, (subject) => resolve(root, subject.project));
            const buildConfiguration = UndefinedOr.map(configuration, (name) => ({ configuration: name }));
            const subject =
                files.length === 1
                    ? files[0]
                    : yield* writeSolution(
                          yield* fs.makeTempDirectoryScoped({ directory }),
                          files.map((path) => ({ path, buildConfiguration })),
                      );
            yield* runProcess([...cli, 'restore', subject, ...(changed ? ['--force'] : []), ...(configuration === undefined ? [] : [`-p:Configuration=${configuration}`]), ...(words ?? [])], { cwd: resolve(root, posix.dirname(solution)), env: MsbuildAnalyzer.environment, stdout: 'inherit', stderr: 'inherit' });
        }, Effect.scoped),
        { discard: true },
    );
    const after = read();
    yield* subjects.length === 0 ? Effect.void : fs.writeFileString(record, Formatter.formatJson({ ...restored, ...Record.map(rows, ({ inputs }) => after(inputs)), ...(installs && { [installed]: pinned }) }));
    return cli;
}, NxRuntime.provide);

const writeSolution = Effect.fnUntraced(function* (directory: string, projects: readonly { readonly path: string; readonly requires?: readonly string[]; readonly buildConfiguration?: { readonly configuration: string; readonly platform?: string } | undefined; readonly isBuilt?: boolean }[]) {
    const file = join(directory, 'batch.slnx');
    const element = (name: string, attributes: Record.ReadonlyRecord<string, string>, children: readonly Xml.Element[] = []): Xml.Element => ({ name, attributes, children });
    const rule = (name: string, Project: string) => element(name, { Solution: '*|*', Project });
    const configurations = Array.dedupe(Array.flatMapNullishOr(projects, ({ buildConfiguration }) => buildConfiguration?.configuration)).map((Name) => element('BuildType', { Name }));
    const text = yield* MsbuildAnalyzer.encodeXml(
        element('Solution', {}, [
            ...(configurations.length > 0 ? [element('Configurations', {}, configurations)] : []),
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

const decodeRestored = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.String)));
const decodeSubject = Schema.decodeUnknownOption(Options);

// --- [COMPOSITION] ---------------------------------------------------------------------

const restoreExecutor = Object.assign(
    executor.batch(Options, (tasks, context) => Stream.fromIterable(tasks.map(({ id }) => ({ task: id, result: { success: true, terminalOutput: '' } }))).pipe(Stream.onStart(prepare(context, tasks[0]?.options.__unparsed__ ?? [], tasks)))),
    { prepare, writeSolution },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { restoreExecutor };
