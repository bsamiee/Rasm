import { join, posix, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

import { restore } from '#/restore';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const format = executor.batch(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Project file, relative to the workspace root' }),
        sources: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders and files the project compiles, relative to the workspace root, as the load holds every project it references' }),
        nested: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Folders of referenced projects inside its own, relative to the workspace root' }),
        command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Arguments of dotnet before the subject it formats' }),
        env: executor.env,
    }).annotate({ description: 'Runs dotnet format over the batched projects of one command and every target framework of theirs in one workspace load, failing the projects its findings name' }),
    (tasks, context) =>
        Stream.fromIterable(Record.values(Array.groupBy(tasks, ({ options: { command, env, __unparsed__ }, project }) => Formatter.formatJson([command, env, __unparsed__, Struct.pick(project.data.metadata ?? {}, ['compilerDependencies'])])))).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const { root } = context;
                    yield* restore(context, group);
                    const fs = yield* FileSystem.FileSystem;
                    const { command, env, __unparsed__ } = Array.headNonEmpty(group).options;
                    const directory = yield* fs.makeTempDirectoryScoped();
                    const solution = join(directory, 'batch.slnx');
                    yield* Stream.fromIterable(Xml.toEvents({ name: 'Solution', attributes: {}, children: group.map(({ options }) => ({ name: 'Project', attributes: { Path: resolve(root, options.project) }, children: [] })) })).pipe(
                        Stream.pipeThroughChannel(Xml.encodeString()),
                        Stream.mkString,
                        Effect.flatMap((text) => fs.writeFileString(solution, text)),
                    );
                    const nested = Array.difference(
                        group.flatMap(({ options }) => options.nested),
                        group.map(({ options }) => `${posix.dirname(options.project)}/`),
                    );
                    const scoped = __unparsed__.some((word) => word === '--include' || word.startsWith('--include='));
                    const scope = scoped ? [] : ['--include', ...Array.dedupe(group.flatMap(({ options }) => options.sources)), ...(nested.length > 0 ? ['--exclude', ...nested] : [])];
                    const { success, stdout, stderr, message } = yield* run(['dotnet', ...command, solution, '--no-restore', ...scope, ...__unparsed__], { cwd: root, env: { ...MsbuildAnalyzer.environment, ...env, TMPDIR: directory } }).pipe(
                        Effect.map((ran) => ({ ...ran, success: true, message: '' })),
                        Effect.catchTag('ExitError', (failed) => Effect.succeed({ stdout: failed.stdout, stderr: failed.stderr, success: false, message: failed.message })),
                    );
                    const owners = Array.map(group, ({ id, options }) => ({ id, suffix: `[${resolve(root, options.project)}]` }));
                    const findings = Array.dedupe(Array.fromIterable(String.linesIterator(stderr)).filter(String.isNonEmpty)).map((line) => ({ line, owner: owners.find(({ suffix }) => line.endsWith(suffix))?.id }));
                    const isolated = findings.length > 0 && findings.every(({ owner }) => owner !== undefined);
                    return owners.map(({ id }) => {
                        const own = findings.filter(({ owner }) => owner === undefined || owner === id).map(Struct.get('line'));
                        return { task: id, result: { success: success || (isolated && own.length === 0), terminalOutput: success || isolated ? own.join('\n') : [stdout, stderr, message].filter(String.isNonEmpty).join('\n') } };
                    });
                }, Effect.scoped),
            ),
            Stream.flattenIterable,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { format };
