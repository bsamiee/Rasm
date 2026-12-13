import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { registerHooks, syncBuiltinESMExports } from 'node:module';
import { delimiter } from 'node:path';
import { env } from 'node:process';
import { pathToFileURL, URL } from 'node:url';
import { getCallSites } from 'node:util';
import workerThreads from 'node:worker_threads';
import { Formatter, Match, Predicate, Schema } from 'effect';
import { TraceEvent } from '#/trace-event';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEAVY = /^(?:@nx\/js|@effect\/platform-node|typescript)(?:\/|$)/u;
const NX_READERS = ['plugin-cache-utils', '/daemon/client/'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const locations = (path: string) => [path, pathToFileURL(path).href];

const wrap = <O extends object, K extends keyof O & string>(owner: O, names: readonly K[], record: (kind: K, what: unknown) => void) =>
    names.forEach((name) => {
        const held = owner[name];
        assert.ok(typeof held === 'function');
        Object.defineProperty(owner, name, {
            value: new Proxy(held, {
                apply(target, receiver: unknown, args: readonly unknown[]): unknown {
                    record(name, args[0]);
                    return Reflect.apply(target, receiver, args);
                },
            }),
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { GRAPH_TRACE, GRAPH_PLUGINS, GRAPH_NX } = env;
assert.ok(GRAPH_TRACE !== undefined && GRAPH_PLUGINS !== undefined && GRAPH_NX !== undefined);
const traced = fs.openSync(GRAPH_TRACE, 'a');
const owners = GRAPH_PLUGINS.split(delimiter).flatMap(locations);
const nx = locations(GRAPH_NX);
const ownedBy = (scripts: readonly string[], at: string) => scripts.some((script) => at.startsWith(script));
const encode = Schema.encodeSync(TraceEvent);
const writeEvent = (event: typeof TraceEvent.Type) => {
    fs.writeSync(traced, `${encode(event)}\n`);
};
const describe = Match.type<unknown>().pipe(
    Match.when(Predicate.isString, (text) => text),
    Match.when(
        (value: unknown): value is URL => value instanceof URL,
        ({ href }) => href,
    ),
    Match.orElse(Formatter.format),
);
const stackInfo = () => {
    const frames = getCallSites().map(({ scriptName }) => scriptName);
    return {
        at: frames.find((frame) => ownedBy(owners, frame)) ?? '',
        throughNx: frames.some((frame) => ownedBy(nx, frame) && NX_READERS.some((reader) => frame.includes(reader))),
        outsideNx: !frames.some((frame) => ownedBy(nx, frame)),
    };
};
const logEffect = (kind: string, what: unknown) => {
    const { at, outsideNx } = stackInfo();
    writeEvent({ kind, what: describe(what), at, owned: at !== '' || outsideNx });
};
const logRead = (kind: string, what: unknown) => {
    const { at, throughNx } = stackInfo();
    if (at !== '' && !throughNx) {
        writeEvent({ kind, what: describe(what), at, owned: true });
    }
};

wrap(childProcess, ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork'], logEffect);
wrap(fs, ['writeFile', 'writeFileSync', 'appendFile', 'appendFileSync'], logEffect);
wrap(fs.promises, ['writeFile', 'appendFile'], logEffect);
wrap(fs, ['readFile', 'readFileSync', 'readdir', 'readdirSync'], logRead);
wrap(fs.promises, ['readFile', 'readdir'], logRead);
Object.assign(workerThreads, {
    Worker: class extends workerThreads.Worker {
        constructor(...args: ConstructorParameters<typeof workerThreads.Worker>) {
            logEffect('Worker', args[0]);
            super(...args);
        }
    },
});

const pendingImports = new Map<string, { readonly specifier: string; readonly at: string }>();
registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const resolved = nextResolve(specifier, context);
        const heavy = HEAVY.test(specifier);
        const at = context.parentURL;
        if (heavy) {
            pendingImports.delete(resolved.url);
        }
        if (heavy && at !== undefined && ownedBy(owners, at)) {
            pendingImports.set(resolved.url, { specifier, at });
        }
        return resolved;
    },
    load: (url, context, nextLoad) => {
        const hit = pendingImports.get(url);
        pendingImports.delete(url);
        if (hit !== undefined) {
            writeEvent({ kind: 'import', what: hit.specifier, at: hit.at, owned: true });
        }
        return nextLoad(url, context);
    },
});
syncBuiltinESMExports();
