import { registerHooks } from 'node:module';
import { argv, stdout } from 'node:process';

// --- [VALUES] --------------------------------------------------------------------------

const [binary = '', source = ''] = argv.slice(2);
const globals = ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'setImmediate', 'clearImmediate', 'queueMicrotask', 'fetch'];
const reached = new Set<string>();

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const hooks = registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const resolved = nextResolve(specifier, { ...context, conditions: ['browser', ...context.conditions] });
        reached.add(resolved.url);
        return resolved;
    },
});

const { Shell } = await import('@rasm/shell/shell').finally(() => hooks.deregister());
const [{ layer }, { Effect, FileSystem, Schema }, { processor }] = await Promise.all([import('@effect/platform-node/NodeServices'), import('effect'), import('sh-syntax/sync')]);

const { shell, dialect } = await Effect.gen(function* () {
    const service = yield* Shell.make({ processor });
    return { shell: service, dialect: yield* service.probeDialect({ binary, environment: {}, timeout: '2 minutes' }) };
}).pipe(Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})), Effect.provide(layer), Effect.runPromise);

globals.forEach((name) => {
    Reflect.deleteProperty(globalThis, name);
});

const {
    tree: { syntax },
} = Effect.runSync(shell.parse(source, { dialect }));

stdout.write(Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Unknown))({ reached: [...reached], left: globals.filter((name) => name in globalThis), syntax }));
