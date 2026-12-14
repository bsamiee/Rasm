import { stderr } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Cause, Config, ConfigProvider, Effect, Option, Schema } from 'effect';
import { Metal } from '#/metal';

// --- [MODELS] --------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.defaulted(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    headers: executor.defaulted(Schema.Array(Schema.String), [], 'Workspace-relative header globs scanned for incremental dependency tracking'),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const analyze = executor(
    Schema.Struct({
        config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }),
        groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths and header globs' }),
        triggers: executor.defaulted(Schema.Array(Schema.String), [], 'Additional workspace-relative manifest files whose changes force full analysis'),
        slots: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))).annotate({ description: 'Concurrency divisor splitting available CPU cores across parallel shader tasks' }),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs Metal static analysis and LLVM AIR recursion checks over shader groups' }),
    function* ({ config, groups, triggers, slots: configuredSlots, dryRun }, { root, project }) {
        yield* dryRun ? Cause.done(`would analyze ${groups.flatMap(({ units }) => units).length} Metal shaders with ${config}`) : Effect.void;
        const [environment, cacheDirectory, nxTaskProject] = yield* Config.all([Metal.configuration, Config.option(Config.String('CACHE_DIR')).pipe(Config.map(Option.getOrUndefined)), Config.option(Config.String('NX_TASK_TARGET_PROJECT'))]).parse(ConfigProvider.fromEnv({ preserveEmptyStrings: true }));
        const changes = yield* Config.schema(Metal.files, Metal.scope.env).pipe(
            Config.withDefault(null),
            Config.map((files) => (files === null ? null : new Set(files))),
        );
        const slots = configuredSlots ?? (Option.isSome(nxTaskProject) ? 2 : 1);
        yield* Metal.analyze({ cwd: root, config, groups, triggers, changes, cacheDirectory, environment, slots }).pipe(
            Effect.tap(({ diagnostics }) => (diagnostics.length > 0 ? Effect.sync(() => stderr.write(diagnostics)) : Effect.void)),
            Effect.filterOrFail(
                ({ passed }) => passed,
                () => NxError.of({ _tag: 'Refused', detail: 'Metal static analysis or AIR recursion check failed' }, project.name),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
