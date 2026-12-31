import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = fileURLToPath(new URL('../../..', import.meta.url));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFindings = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ ruleId: Schema.String, file: Schema.String }))));

// --- [FIXTURES] ------------------------------------------------------------------------

const ALIASES = '#define RELAY sdk::Size\ntypedef uint32_t Ordinal;\n';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('ast-grep configuration of the workspace', (methods) => {
    methods.effect(
        'reports and accepts the samples of every rule',
        Effect.fnUntraced(function* () {
            const { stdout } = yield* runProcess(['ast-grep', 'test'], { cwd: ROOT });
            assert.match(stdout, /test result: ok\. \d+ passed; 0 failed/v);
        }),
    );

    methods.effect(
        'reads alias rules in each native file, and leaves typedefs of C headers to C',
        Effect.fnUntraced(function* () {
            const cwd = yield* temporaryFolder({ 'unit.cpp': ALIASES, 'unit.m': ALIASES, 'unit.mm': ALIASES, 'unit.metal': ALIASES, 'wire.h': ALIASES });
            const { stdout } = yield* runProcess(['ast-grep', 'scan', '--config', `${ROOT}/sgconfig.yml`, '--filter', '^no-(?:type-alias-cpp|redundant-native-typedef)$', '--json=compact', '.'], { cwd, accepts: (result) => result.hasExitCode(1) });
            const rules = Map.groupBy(yield* decodeFindings(stdout), ({ file }) => file.replace(/^\.\//v, ''));
            const both = ['no-redundant-native-typedef', 'no-type-alias-cpp'];

            assert.deepStrictEqual(Object.fromEntries([...rules].map(([file, findings]) => [file, findings.map(({ ruleId }) => ruleId).toSorted()])), { 'unit.cpp': both, 'unit.m': both, 'unit.mm': both, 'unit.metal': both, 'wire.h': ['no-type-alias-cpp'] });
        }),
    );
});
