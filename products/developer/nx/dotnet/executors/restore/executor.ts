import { join, posix, resolve } from 'node:path';
import type { ExecutorContext } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, Formatter, Option, Record, Schema, Stream, Struct } from 'effect';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [VALUES] --------------------------------------------------------------------------

const RESTORE = `${NxWorkspace.readPackageManifest(import.meta.url).name}:restore`;
const SOLUTIONS: ReadonlySet<string> = new Set(['.sln', '.slnx']);

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ project: Schema.NonEmptyString.annotate({ description: 'Project or solution file, relative to the workspace root' }), configuration: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'MSBuild configuration to restore in' }) }).annotate({
    description: 'Restores the NuGet packages of the batched projects and of every project they reference in one run, writing their lock files outside CI',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSubject = Schema.decodeUnknownOption(Options);

const writeSolution = Effect.fnUntraced(function* (directory: string, projects: readonly string[]) {
    const file = join(directory, 'batch.slnx');
    const text = yield* MsbuildAnalyzer.encode({ name: 'Solution', attributes: {}, children: projects.map((path) => ({ name: 'Project', attributes: { Path: path }, children: [] })) });
    yield* FileSystem.FileSystem.use((fs) => fs.writeFileString(file, text));
    return file;
});

const prepare = Effect.fnUntraced(function* ({ root, projectGraph, projectName, configurationName, taskGraph }: ExecutorContext, words: readonly string[] = []) {
    const fs = yield* FileSystem.FileSystem;
    const directory = NxWorkspace.dataDirectory(root, 'msbuild');
    const record = join(directory, 'restored');
    yield* Runtime.hold(`${record}.lock`);
    const invocation = yield* Config.option(Config.NonEmptyString(NxWorkspace.invocation));
    const [held, ...lines] = Option.match(yield* NxWorkspace.read(record), { onNone: Array.empty<string>, onSome: (text) => text.split('\n') });
    const restored = new Set(words.length === 0 && Option.exists(invocation, (id) => id === held) ? lines : []);
    const pending = (targets: readonly { readonly project: string; readonly configuration?: string | undefined }[]) =>
        new Map(
            targets
                .flatMap(({ project, configuration = '' }) =>
                    Record.values(projectGraph.nodes[project]?.data.targets ?? {})
                        .filter((target) => target.executor === RESTORE)
                        .flatMap(({ options, configurations }) => Option.toArray(decodeSubject({ ...options, ...configurations?.[configuration] }))),
                )
                .map((subject) => [Formatter.formatJson(subject), subject] as const)
                .filter(([key]) => !restored.has(key)),
        );
    const planned = Record.values(taskGraph?.tasks ?? {}).map(Struct.get('target'));
    const own = projectName === undefined ? planned : [{ project: projectName, configuration: configurationName }];
    const subjects = pending(own).size === 0 || Option.isNone(invocation) ? pending(own) : pending([...own, ...planned]);
    yield* Effect.forEach(
        Record.values(Array.groupBy(subjects.values(), ({ project, configuration = '' }) => Formatter.formatJson([configuration, SOLUTIONS.has(posix.extname(project)) ? project : '']))),
        Effect.fnUntraced(function* (group) {
            const [{ project, configuration }] = group;
            const files = Array.map(group, (subject) => resolve(root, subject.project));
            const subject = files.length === 1 ? files[0] : yield* Effect.flatMap(fs.makeTempDirectoryScoped({ directory }), (folder) => writeSolution(folder, files));
            yield* run(['dotnet', 'restore', subject, ...(configuration === undefined ? [] : [`-p:Configuration=${configuration}`]), ...words], { cwd: resolve(root, SOLUTIONS.has(posix.extname(project)) ? posix.dirname(project) : '.'), env: MsbuildAnalyzer.environment, stdout: 'inherit', stderr: 'inherit' });
        }, Effect.scoped),
        { discard: true },
    );
    yield* Option.match(invocation, { onNone: () => Effect.void, onSome: (id) => fs.writeFileString(record, [id, ...restored, ...subjects.keys()].join('\n')) });
}, Effect.scoped);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const restore = Object.assign(
    executor.batch(Options, (tasks, context) => Stream.fromIterable(tasks.map(({ id }) => ({ task: id, result: { success: true, terminalOutput: '' } }))).pipe(Stream.onStart(prepare(context, tasks[0]?.options.__unparsed__)))),
    { prepare, writeSolution },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { restore };
