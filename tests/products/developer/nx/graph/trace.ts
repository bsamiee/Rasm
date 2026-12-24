import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { registerHooks, syncBuiltinESMExports } from 'node:module';
import { delimiter } from 'node:path';
import process from 'node:process';
import { pathToFileURL, URL } from 'node:url';
import { getCallSites } from 'node:util';
import workerThreads from 'node:worker_threads';
import { Array, Formatter, Match, Predicate, Schema } from 'effect';
import { TraceEvent } from '#/trace-event';

// --- [VALUES] --------------------------------------------------------------------------

const HEAVY = /^(?:@nx\/js|@effect\/platform-node|typescript)(?:\/|$)/v;
const NX_READERS = ['plugin-cache-utils', '/daemon/client/'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const workers = new Set<workerThreads.Worker>();
const Trace = { recording: true, renew: () => Promise.all(Array.map([...workers], (worker) => worker.terminate())).then(() => workers.clear()) };

const locations = (path: string) => [path, pathToFileURL(path).href];
const ownedBy = (scripts: readonly string[], at: string) => scripts.some((script) => at.startsWith(script));

const wrap = <O extends object, K extends keyof O & string>(owner: O, names: readonly K[], record: (kind: K, what: unknown) => void) =>
    names.forEach((name) => {
        const held = owner[name];
        assert.ok(typeof held === 'function');
        Object.defineProperty(owner, name, {
            value: new Proxy(held, {
                apply(target, receiver: unknown, args: readonly unknown[]): unknown {
                    (Trace.recording ? [name] : []).forEach((kind) => record(kind, args[0]));
                    return Reflect.apply(target, receiver, args);
                },
            }),
        });
    });

const encode = Schema.encodeSync(TraceEvent);

const describe = Match.type<unknown>().pipe(
    Match.when(Predicate.isString, (text) => text),
    Match.when(
        (value: unknown): value is URL => value instanceof URL,
        ({ href }) => href,
    ),
    Match.orElse(Formatter.format),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const { GRAPH_TRACE, GRAPH_PLUGINS, GRAPH_NX } = process.env;
assert.ok(GRAPH_TRACE !== undefined && GRAPH_PLUGINS !== undefined && GRAPH_NX !== undefined);
const traced = fs.openSync(GRAPH_TRACE, 'a');
const owners = GRAPH_PLUGINS.split(delimiter).flatMap(locations);
const nx = locations(GRAPH_NX);

const writeEvent = (event: typeof TraceEvent.Type) => {
    fs.writeSync(traced, `${encode(event)}\n`);
};

const stackInfo = () => {
    const frames = getCallSites().map(({ scriptName }) => scriptName);
    return { at: frames.find((frame) => ownedBy(owners, frame)) ?? '', throughNx: frames.some((frame) => ownedBy(nx, frame) && NX_READERS.some((reader) => frame.includes(reader))), outsideNx: !frames.some((frame) => ownedBy(nx, frame)) };
};
const logEffect = (kind: string, what: unknown) => {
    const { at, outsideNx } = stackInfo();
    writeEvent({ kind, what: describe(what), at, owned: at !== '' || outsideNx });
};
const logRead = (kind: string, what: unknown) => {
    const { at, throughNx } = stackInfo();
    writeEvent({ kind, what: describe(what), at, owned: at !== '' && !throughNx });
};
const logLookup = (kind: string, what: unknown) => writeEvent({ kind, what: describe(what), at: '', owned: false });
const logVariable = (name: string) => {
    const { scriptName: reader = '' } = getCallSites().find(({ scriptName }) => scriptName !== import.meta.url) ?? {};
    Array.fromNullishOr(reader.startsWith('node:') ? undefined : name).forEach((read) => logLookup('variable', read));
};

wrap(childProcess, ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork'], logEffect);
wrap(fs, ['writeFile', 'writeFileSync', 'appendFile', 'appendFileSync'], logEffect);
wrap(fs.promises, ['writeFile', 'appendFile'], logEffect);
wrap(fs, ['readFile', 'readFileSync', 'readdir', 'readdirSync'], logRead);
wrap(fs.promises, ['readFile', 'readdir'], logRead);
wrap(fs, ['access', 'accessSync', 'existsSync', 'lstat', 'lstatSync', 'open', 'openSync', 'readlink', 'readlinkSync', 'realpath', 'realpathSync', 'stat', 'statSync'], logLookup);
wrap(fs.promises, ['access', 'lstat', 'open', 'readlink', 'realpath', 'stat'], logLookup);
Object.defineProperty(process, 'env', {
    value: new Proxy(process.env, {
        get(target, name) {
            [name].filter(Predicate.isString).filter(() => Trace.recording).forEach(logVariable);
            return Reflect.get(target, name);
        },
        set: (target, name, value: unknown) => Reflect.set(target, name, value),
    }),
});
Object.assign(workerThreads, {
    Worker: class extends workerThreads.Worker {
        constructor(...args: ConstructorParameters<typeof workerThreads.Worker>) {
            logEffect('Worker', args[0]);
            super(...args);
            workers.add(this);
        }
    },
});

const pendingImports = new Map<string, { readonly specifier: string; readonly at: string }>();
registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const resolved = nextResolve(specifier, context);
        pendingImports.set(resolved.url, { specifier, at: context.parentURL ?? '' });
        return resolved;
    },
    load: (url, context, nextLoad) => {
        Array.fromNullishOr(ownedBy(owners, url) ? url : undefined).forEach((loaded) => logLookup('load', loaded));
        Array.fromNullishOr(pendingImports.get(url))
            .filter(({ specifier, at }) => HEAVY.test(specifier) && ownedBy(owners, at))
            .forEach(({ specifier, at }) => writeEvent({ kind: 'import', what: specifier, at, owned: true }));
        pendingImports.delete(url);
        return nextLoad(url, context);
    },
});
syncBuiltinESMExports();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Trace };
