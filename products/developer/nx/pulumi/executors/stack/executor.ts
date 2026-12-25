import { createRequire } from 'node:module';
import { posix, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { getOutputsForTargetAndConfiguration } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { executor } from '@rasm/nx/executor';
import type { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Cause, ConfigProvider, Effect, MutableRef, Option, Schema, Struct } from 'effect';
import type { PulumiProgram } from '#/program';
import { PulumiProject } from '#/project';

// --- [OPERATIONS] ----------------------------------------------------------------------

const operations = {
    up: { apply: { open: automation.Stack.createOrSelect, run: (stack: automation.Stack, options: automation.UpOptions) => stack.up(options) }, preview: { open: automation.Stack.select, run: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, diff: true }) } },
    destroy: {
        apply: { open: automation.Stack.select, run: (stack: automation.Stack, options: automation.DestroyOptions) => stack.destroy({ ...options, remove: (options.exclude?.length ?? 0) === 0 }) },
        preview: { open: automation.Stack.select, run: (stack: automation.Stack, options: automation.DestroyOptions) => stack.previewDestroy(options) },
    },
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const stackExecutor = executor(
    Schema.Struct({
        cwd: executor.cwd,
        scope: Schema.Literals(['local', 'cloud']).annotate({ description: 'Where the program places its stack' }),
        hosted: executor.withDefault(Schema.Array(Schema.String), [], 'App configs of every project the program hosts'),
        app: Schema.Struct({ config: Schema.NonEmptyString, build: Schema.NonEmptyString }).annotate({ description: 'App config of the hosted project to run and the target building it' }).pipe(Schema.optionalKey),
        operation: executor.withDefault(Schema.Literals(Struct.keys(operations)), 'up', 'Pulumi operation'),
        exclude: executor.withDefault(Schema.Array(Schema.String), [], 'Resource URNs the operation leaves alone'),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Applies, destroys, or previews the stack a Pulumi Automation API program returns' }),
    function* ({ cwd, scope, hosted, app, operation, exclude, dryRun }, { root, project }) {
        const workDir = resolve(root, cwd);
        const { name: pulumiProject } = yield* NxWorkspace.decodeFile(PulumiProject.Json, posix.join(cwd, PulumiProject.file), { root });
        const program = yield* Effect.tryPromise({ try: (): Promise<{ readonly program?: PulumiProgram }> => import(pathToFileURL(createRequire(import.meta.url).resolve(workDir)).href), catch: (cause) => new Cause.UnknownError(cause, `The main module of ${cwd} does not load`) }).pipe(
            Effect.flatMap((loaded) => Effect.fromOption(Option.fromUndefinedOr(loaded.program), () => new Cause.NoSuchElementError(`The main module of ${cwd} exports no program`))),
        );
        const { name, organization, env, resources } = yield* program({
            scope,
            hosted: hosted.map((config) => resolve(root, config)),
            ...(app !== undefined && { app: { config: resolve(root, app.config), outputs: getOutputsForTargetAndConfiguration({ project: project.name, target: app.build }, {}, project).map((output) => resolve(root, output)) } }),
        });
        const failed = (step: string) => (cause: unknown) => new Cause.UnknownError(cause, `Pulumi cannot ${step} stack ${name}`);
        const services = yield* Effect.context<NxRuntime['Services']>().pipe(Effect.provide(ConfigProvider.layerAdd(ConfigProvider.fromUnknown(env), { asPrimary: true })));
        const workspace = yield* Effect.tryPromise({ try: () => automation.LocalWorkspace.create({ workDir, envVars: { ...env }, program: () => Effect.runPromiseWith(services)(resources) }), catch: failed('open') });
        const qualified = organization === undefined ? name : automation.fullyQualifiedStackName(organization, pulumiProject, name);
        const { open, run } = operations[operation][dryRun ? 'preview' : 'apply'];
        const opened = yield* Effect.tryPromise({ try: () => open(qualified, workspace), catch: failed('open') });
        const isCorrupt = MutableRef.make(false);
        yield* Effect.tryPromise({
            try: (signal): Promise<unknown> =>
                run(opened, {
                    exclude: [...exclude],
                    onOutput: (out) => {
                        process.stdout.write(out);
                    },
                    onError: (err) => {
                        process.stderr.write(err);
                    },
                    onEvent: ({ summaryEvent }) => {
                        MutableRef.update(isCorrupt, (wasCorrupt) => wasCorrupt || summaryEvent?.maybeCorrupt === true);
                    },
                    refresh: scope === 'cloud',
                    runProgram: true,
                    signal,
                }),
            catch: failed(dryRun ? 'preview' : operation),
        }).pipe(
            Effect.filterOrFail(
                () => !MutableRef.get(isCorrupt),
                () => failed(operation)('Pulumi reported an invalid resource state'),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { stackExecutor };
