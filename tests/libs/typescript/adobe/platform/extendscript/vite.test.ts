import { runInNewContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { bundleScript } from '@rasm/extendscript/vite';
import { parse } from 'acorn';
import { Cause, Effect, FileSystem, Formatter, Path } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES3 = { ecmaVersion: 3, allowReserved: 'never', preserveParens: true } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(bundleScript, () => {
    it.effect(
        'builds the host script as a strict ES3 script whose writer answers JSON',
        Effect.fnUntraced(function* () {
            const script = yield* Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) });
            yield* Effect.try({ try: () => parse(script, ES3), catch: (cause) => new Cause.UnknownError(cause, script) });
            assert.strictEqual(runInNewContext(`${script}\nhost.ExtendScriptHost.reply(function () { return { ink: [1, "two"] }; });`), '{"_tag":"Value","value":{"ink":[1,"two"]}}');
        }),
    );

    it.effect(
        'bundles an unnamed side-effecting entry through the filtered virtual wrapper into strict ES3',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const entry = path.join(folder, 'effect.ts');
            yield* Effect.all([fs.writeFileString(path.join(folder, 'package.json'), Formatter.formatJson({ name: 'extendscript-fixture' })), fs.writeFileString(entry, 'const label = "ready";\n(globalThis as Record<string, unknown>)["seen"] = label;\n')], { discard: true });
            const script = yield* Effect.tryPromise({ try: () => bundleScript.call({ id: path.join(folder, 'caller.ts') }, './effect.ts'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) });
            yield* Effect.try({ try: () => parse(script, ES3), catch: (cause) => new Cause.UnknownError(cause, script) });
            const sandbox: { seen?: string; globalThis?: unknown } = {};
            sandbox.globalThis = sandbox;
            runInNewContext(script, sandbox);
            assert.strictEqual(sandbox.seen, 'ready');
        }, Effect.provide(layer)),
    );
});
