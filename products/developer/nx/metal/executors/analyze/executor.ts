import { stderr } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Effect, Schema } from 'effect';
import { Metal } from '#/metal';

// --- [TYPES] ---------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.defaulted(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const analyze = executor(
    Schema.Struct({ config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }), groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }) }).annotate({
        description: 'Runs Metal static analysis and LLVM AIR recursion checks over shader groups',
    }),
    function* ({ config, groups }, { root, project }) {
        yield* Metal.analyze({ cwd: root, config, groups }).pipe(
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
