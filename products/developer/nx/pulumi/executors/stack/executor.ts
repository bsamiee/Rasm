import { createRequire } from 'node:module';
import { dirname, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { getOutputsForTargetAndConfiguration } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { executor } from '@rasm/nx/executor';
import type { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Cause, Config, ConfigProvider, Effect, Exit, FileSystem, MutableRef, Option, Record, Schema, Struct } from 'effect';
import type { Program } from '#/program';
import { PulumiProject } from '#/project';

// --- [OPERATIONS] ----------------------------------------------------------------------

const current = { page: Option.some(''), outputs: Record.empty<string, automation.OutputValue>() };

const operations = {
    up: {
        apply: (stack: automation.Stack, options: automation.UpOptions) => stack.up(options).then(({ summary, outputs }) => ({ page: Option.some(`/updates/${summary.version}`), outputs: Record.filter(outputs, ({ secret }) => !secret) })),
        preview: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, diff: true }).then(() => current),
    },
    destroy: {
        apply: (stack: automation.Stack, options: automation.DestroyOptions) => {
            const remove = (options.exclude?.length ?? 0) === 0;
            return stack.destroy({ ...options, remove }).then(({ summary }) => ({ ...current, page: remove ? Option.none<string>() : Option.some(`/updates/${summary.version}`) }));
        },
        preview: (stack: automation.Stack, options: automation.DestroyOptions) => stack.previewDestroy(options).then(() => current),
    },
};

const encodeRecord = Schema.encodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            project: Schema.NonEmptyString,
            stack: Schema.NonEmptyString,
            operation: Schema.Literals([...Struct.keys(operations), 'preview']),
            result: Schema.Literals(['succeeded', 'failed']),
            summary: Schema.OptionFromOptionalKey(Schema.Unknown),
            url: Schema.OptionFromOptionalKey(Schema.String),
            outputs: Schema.Record(Schema.String, Schema.Unknown),
        }),
    ),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const stack = executor(
    Schema.Struct({
        cwd: executor.cwd,
        scope: Schema.Literals(['local', 'cloud']).annotate({ description: 'Where the program places its stack' }),
        hosted: executor.defaulted(Schema.Array(Schema.String), [], 'App configs of every project the program hosts'),
        app: Schema.Struct({ config: Schema.NonEmptyString, build: Schema.NonEmptyString }).annotate({ description: 'App config of the hosted project to run and the target building it' }).pipe(Schema.optionalKey),
        operation: executor.defaulted(Schema.Literals(Struct.keys(operations)), 'up', 'Pulumi operation'),
        exclude: executor.defaulted(Schema.Array(Schema.String), [], 'Resource URNs the operation leaves alone'),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Applies, destroys, or previews the stack a Pulumi Automation API program returns' }),
    function* ({ cwd, scope, hosted, app, operation, exclude, dryRun }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const workDir = resolve(root, cwd);
        const { name: pulumiProject } = yield* NxWorkspace.decodeFile(PulumiProject.Document, posix.join(cwd, PulumiProject.file), { root });
        const program = yield* Effect.tryPromise({ try: (): Promise<{ readonly program?: Program }> => import(pathToFileURL(createRequire(import.meta.url).resolve(workDir)).href), catch: (cause) => new Cause.UnknownError(cause, `The main module of ${cwd} does not load`) }).pipe(
            Effect.flatMap((loaded) => Effect.fromOption(Option.fromUndefinedOr(loaded.program), () => new Cause.NoSuchElementError(`The main module of ${cwd} exports no program`))),
        );
        const { name, organization, env, resources } = yield* program({
            scope,
            hosted: hosted.map((config) => resolve(root, config)),
            ...(app !== undefined && { app: { config: resolve(root, app.config), outputs: getOutputsForTargetAndConfiguration({ project: project.name, target: app.build }, {}, project).map((output) => resolve(root, output)) } }),
        });
        const failed = (step: string) => (cause: unknown) => new Cause.UnknownError(cause, `Pulumi cannot ${step} stack ${name}`);
        const services = yield* Effect.context<Runtime['Services']>().pipe(Effect.provide(ConfigProvider.layerAdd(ConfigProvider.fromUnknown(env), { asPrimary: true })));
        const workspace = yield* Effect.tryPromise({ try: () => automation.LocalWorkspace.create({ workDir, envVars: { ...env }, program: () => Effect.runPromiseWith(services)(resources) }), catch: failed('open') });
        const qualified = organization === undefined ? name : automation.fullyQualifiedStackName(organization, pulumiProject, name);
        const [opened, account] = yield* Effect.all(
            [
                Effect.tryPromise({ try: () => (operation === 'up' && !dryRun ? automation.Stack.createOrSelect : automation.Stack.select)(qualified, workspace), catch: failed('open') }),
                organization === undefined ? Effect.succeedNone : Effect.option(Effect.tryPromise({ try: () => workspace.whoAmI(), catch: failed('identify the account of') })),
            ],
            { concurrency: 'unbounded' },
        );
        const summary = MutableRef.make(Option.none<automation.SummaryEvent>());
        const record = Option.map(yield* Config.option(Config.NonEmptyString('RUNNER_TEMP')), (temporary) => join(temporary, 'stacks', `${name}.ndjson`));
        const isRefreshed = yield* Option.match(record, { onNone: () => Effect.succeed(false), onSome: (file) => fs.exists(file) });
        yield* Effect.tryPromise({
            try: (signal) =>
                operations[operation][dryRun ? 'preview' : 'apply'](opened, {
                    exclude: [...exclude],
                    onOutput: (out) => {
                        process.stdout.write(out);
                    },
                    onError: (err) => {
                        process.stderr.write(err);
                    },
                    onEvent: ({ summaryEvent }) => {
                        MutableRef.update(summary, (seen) => Option.orElse(Option.fromUndefinedOr(summaryEvent), () => seen));
                    },
                    refresh: scope === 'cloud' && !isRefreshed,
                    runProgram: true,
                    signal,
                }),
            catch: failed(dryRun ? 'preview' : operation),
        }).pipe(
            Effect.filterOrFail(
                () => !summary.pipe(MutableRef.get, Option.exists(Struct.get('maybeCorrupt'))),
                () => failed(operation)('Pulumi reported an invalid resource state'),
            ),
            Effect.onExit(
                Effect.fnUntraced(function* (exit) {
                    const { page, outputs } = exit.pipe(
                        Exit.getSuccess,
                        Option.getOrElse(() => current),
                    );
                    const url = Option.all({ page, console: Option.flatMapNullishOr(account, Struct.get('url')) }).pipe(Option.map(({ page: path, console }) => new URL(`/${qualified}${path}`, console).href));
                    const text = yield* encodeRecord({ project: project.name, stack: qualified, operation: dryRun ? 'preview' : operation, result: Exit.isSuccess(exit) ? 'succeeded' : 'failed', summary: MutableRef.get(summary), url, outputs });
                    yield* Option.match(record, { onNone: () => Effect.void, onSome: (file) => Effect.andThen(fs.makeDirectory(dirname(file), { recursive: true }), fs.writeFileString(file, `${text}\n`, { flag: 'a' })) });
                }),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { stack };
