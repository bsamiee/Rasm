import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { bundleScript } from '@rasm/extendscript/vite';
import { runEcmaScript } from '@rasm/testing/adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Cause, Effect, Formatter, Path, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundled = (id: string, entry: string, name?: string) => Effect.tryPromise({ try: () => bundleScript.call({ id }, entry, name), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(bundleScript, () => {
    it.effect(
        'builds the host script as an ES3 script whose writer answers JSON',
        Effect.fnUntraced(function* () {
            const script = yield* bundled(import.meta.filename, '@rasm/extendscript/host.es5', 'host');
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))(runEcmaScript(`${script}\nhost.ExtendScriptHost.reply(function () { return { ink: [1, "two"] }; });`, 3)), { _tag: 'Value', value: { ink: [1, 'two'] } });
        }),
    );

    it.effect(
        'bundles an entry with no export name into an ES3 script that runs its side effects',
        Effect.fnUntraced(function* () {
            const path = yield* Path.Path;
            const folder = yield* temporaryFolder({ 'package.json': '{}', 'effect.ts': 'const label = "ready";\n(globalThis as Record<string, unknown>)["seen"] = label;\n' });
            const script = yield* bundled(path.join(folder, 'caller.ts'), './effect.ts');
            assert.strictEqual(runEcmaScript(`${script}\nseen;`, 3), 'ready');
        }, Effect.provide(layer)),
    );
});
