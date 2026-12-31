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
import { Separators } from '#/separators';
import { TraceEvent } from '#/trace-event';

// --- [VALUES] --------------------------------------------------------------------------

const HEAVY = /^(?:@nx\/js|@effect\/platform-node|typescript)(?:\/|$)/v;
const NX_READERS = ['plugin-cache-utils', '/daemon/client/'];
const SEPARATED = { url: 'separated:path', format: 'module', shortCircuit: true };
const Trace = { recording: true };

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeSync(TraceEvent);
const locations = (path: string) => [path, pathToFileURL(path).href];
const ownedBy = (scripts: readonly string[], location: string) => scripts.some((script) => location.startsWith(script));

const describe = Match.type<unknown>().pipe(
    Match.when(Predicate.isString, (text) => text),
    Match.when(
        (value: unknown): value is URL => value instanceof URL,
        ({ href }) => href,
    ),
    Match.orElse(Formatter.format),
);

const wrap = <O extends object, K extends keyof O & string>(owner: O, names: readonly K[], record: (kind: K, resource: unknown) => void) =>
    names.forEach((name) => {
        const original = owner[name];
        assert.ok(typeof original === 'function');
        Object.defineProperty(owner, name, {
            value: new Proxy(original, {
                apply(target, receiver: unknown, args: readonly unknown[]): unknown {
                    (Trace.recording ? [name] : []).forEach((kind) => record(kind, args[0]));
                    return Reflect.apply(target, receiver, args);
                },
            }),
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const { GRAPH_TRACE, GRAPH_PLUGINS, GRAPH_NX } = process.env;
assert.ok(GRAPH_TRACE !== undefined && GRAPH_PLUGINS !== undefined && GRAPH_NX !== undefined);
const traced = fs.openSync(GRAPH_TRACE, 'a');
const owners = GRAPH_PLUGINS.split(delimiter).flatMap(locations);
const nx = locations(GRAPH_NX);

const writeEvent = (event: typeof TraceEvent.Type) => {
    fs.writeSync(traced, `${encode(event)}\n`);
};

const recordLookup = (kind: string, resource: unknown) => writeEvent({ kind, resource: describe(resource), caller: '', fromPlugin: false });

// --- [RUNTIME_HOOKS]

const stackInfo = () => {
    const frames = getCallSites().map(({ scriptName }) => scriptName);
    return { caller: frames.find((frame) => ownedBy(owners, frame)) ?? '', throughNx: frames.some((frame) => ownedBy(nx, frame) && NX_READERS.some((reader) => frame.includes(reader))), outsideNx: !frames.some((frame) => ownedBy(nx, frame)) };
};

const recordEffect = (kind: string, resource: unknown) => {
    const { caller, outsideNx } = stackInfo();
    writeEvent({ kind, resource: describe(resource), caller, fromPlugin: caller !== '' || outsideNx });
};

const recordRead = (kind: string, resource: unknown) => {
    const { caller, throughNx } = stackInfo();
    writeEvent({ kind, resource: describe(resource), caller, fromPlugin: caller !== '' && !throughNx });
};

wrap(childProcess, ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork'], recordEffect);
wrap(fs, ['writeFile', 'writeFileSync', 'appendFile', 'appendFileSync'], recordEffect);
wrap(fs.promises, ['writeFile', 'appendFile'], recordEffect);
wrap(fs, ['readFile', 'readFileSync', 'readdir', 'readdirSync'], recordRead);
wrap(fs.promises, ['readFile', 'readdir'], recordRead);
wrap(fs, ['access', 'accessSync', 'existsSync', 'lstat', 'lstatSync', 'open', 'openSync', 'readlink', 'readlinkSync', 'realpath', 'realpathSync', 'stat', 'statSync'], recordLookup);
wrap(fs.promises, ['access', 'lstat', 'open', 'readlink', 'realpath', 'stat'], recordLookup);

Object.defineProperty(process, 'env', {
    value: new Proxy(process.env, {
        get(target, name): unknown {
            const { scriptName: reader = '' } = getCallSites().find(({ scriptName }) => scriptName !== import.meta.url) ?? {};
            (Trace.recording && !/^node:|\/node_modules\//v.test(reader) ? [name] : []).filter(Predicate.isString).forEach((read) => {
                recordLookup('variable', read);
            });
            return Reflect.get(target, name);
        },
        set: (target, name, value: unknown) => Reflect.set(target, name, value),
    }),
});

Object.assign(workerThreads, {
    Worker: class extends workerThreads.Worker {
        constructor(...args: ConstructorParameters<typeof workerThreads.Worker>) {
            recordEffect('Worker', args[0]);
            super(...args);
        }
    },
});

// --- [MODULE_HOOKS]

const separated = `import { Separators } from '${import.meta.resolve('#/separators')}';
export const { ${Object.keys(Separators.path).join(', ')} } = Separators.path;
export default Separators.path;`;

const pendingImports = new Map<string, { readonly specifier: string; readonly caller: string }>();

registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const caller = context.parentURL ?? '';
        const resolved = specifier === 'node:path' && ownedBy(owners, caller) ? SEPARATED : nextResolve(specifier, context);
        pendingImports.set(resolved.url, { specifier, caller });
        return resolved;
    },
    load: (url, context, nextLoad) => {
        Array.fromNullishOr(ownedBy(owners, url) ? url : undefined).forEach((loaded) => recordLookup('load', loaded));
        Array.fromNullishOr(pendingImports.get(url))
            .filter(({ specifier, caller }) => HEAVY.test(specifier) && ownedBy(owners, caller))
            .forEach(({ specifier, caller }) => writeEvent({ kind: 'import', resource: specifier, caller, fromPlugin: true }));
        pendingImports.delete(url);
        return url === SEPARATED.url ? { ...SEPARATED, source: separated } : nextLoad(url, context);
    },
});

syncBuiltinESMExports();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Trace };
