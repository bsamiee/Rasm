import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { delimiter, dirname, join } from 'node:path';
import { env, execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Result, Schema } from 'effect';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TRACER = `data:text/javascript,${encodeURIComponent(String.raw`
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { registerHooks, syncBuiltinESMExports } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import workerThreads from 'node:worker_threads';
const traced = fs.openSync(process.env.GRAPH_TRACE, 'a');
const owners = process.env.GRAPH_PLUGINS.split(path.delimiter).flatMap((owner) => [owner, pathToFileURL(owner).href]);
const nxMatchers = [process.env.GRAPH_NX, pathToFileURL(process.env.GRAPH_NX).href];
const heavy = /^(?:@nx\/js|@effect\/platform-node|typescript)(?:\/|$)/u;
const writeEvent = (event) => fs.writeSync(traced, JSON.stringify(event) + '\n');
const stackInfo = () => {
    const frames = (new Error().stack ?? '').split('\n').slice(2);
    const at = frames.find((frame) => owners.some((owner) => frame.includes(owner)))?.trim() ?? '';
    const throughNxCache = frames.some((frame) => frame.includes('plugin-cache-utils'));
    const outsideNx = !frames.some((frame) => nxMatchers.some((matcher) => frame.includes(matcher)));
    return { at, throughNxCache, outsideNx };
};
const logEffect = (kind, what) => {
    const { at, outsideNx } = stackInfo();
    writeEvent({ kind, what: String(what), at, owned: at !== '' || outsideNx });
};
const logRead = (kind, what) => {
    const { at, throughNxCache } = stackInfo();
    if (at !== '' && !throughNxCache) {
        writeEvent({ kind, what: String(what), at, owned: true });
    }
};
const wrap = (owner, names, recorder) => names.forEach((name) => { const held = owner[name]; owner[name] = function (...args) { recorder(name, args[0]); return held.apply(this, args); }; });
wrap(childProcess, ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork'], logEffect);
wrap(fs, ['writeFile', 'writeFileSync', 'appendFile', 'appendFileSync'], logEffect);
wrap(fs.promises, ['writeFile', 'appendFile'], logEffect);
wrap(fs, ['readFile', 'readFileSync', 'readdir', 'readdirSync'], logRead);
wrap(fs.promises, ['readFile', 'readdir'], logRead);
const Held = workerThreads.Worker;
workerThreads.Worker = class extends Held { constructor(file, options) { logEffect('Worker', file); super(file, options); } };
const pendingImports = new Map();
registerHooks({
    resolve: (specifier, context, nextResolve) => {
        const resolved = nextResolve(specifier, context);
        if (heavy.test(specifier)) {
            if (context.parentURL !== undefined && owners.some((owner) => context.parentURL.includes(owner))) {
                pendingImports.set(resolved.url, { specifier, at: context.parentURL });
            } else {
                pendingImports.delete(resolved.url);
            }
        }
        return resolved;
    },
    load: (url, context, nextLoad) => {
        const hit = pendingImports.get(url);
        if (hit !== undefined) {
            pendingImports.delete(url);
            writeEvent({ kind: 'import', what: hit.specifier, at: hit.at, owned: true });
        }
        return nextLoad(url, context);
    },
});
syncBuiltinESMExports();
`)}`;

// --- [MODELS] --------------------------------------------------------------------------

const Event = Schema.fromJsonString(Schema.Struct({ kind: Schema.String, what: Schema.String, at: Schema.String, owned: Schema.Boolean }));

// --- [SERVICES] ------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const OWNERS = {
    GRAPH_PLUGINS: [join(workspaceRoot, 'products/developer/nx'), dirname(fileURLToPath(import.meta.resolve('@rasm/nx/package.json')))].join(delimiter),
    GRAPH_NX: dirname(fileURLToPath(import.meta.resolve('nx/package.json'))),
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('warm workspace graph', () => {
    it('starts no process or thread, reads or writes no files, and imports no heavy runtime from plugin code once warm', ({ scratch }) => {
        const trace = join(scratch('nx-graph-'), 'trace.jsonl');
        const graph = () =>
            execFileSync(
                ...Workspace.spawned(execPath, [NX, 'show', 'projects', '--json'], {
                    cwd: workspaceRoot,
                    env: { ...env, ...OWNERS, NX_DAEMON: 'false', NODE_OPTIONS: `--import=${TRACER}`, GRAPH_TRACE: trace },
                    stdio: ['ignore', 'pipe', 'pipe'],
                }),
            );
        graph();
        writeFileSync(trace, '');

        graph();

        const raw = readFileSync(trace, 'utf-8').trim();
        const events = raw === '' ? [] : Result.getOrThrow(Schema.decodeResult(Schema.Array(Event))(raw.split('\n')));

        expect([events.some(({ what }) => what.startsWith(nxProjectGraph)), events.filter(({ owned }) => owned)]).toStrictEqual([true, []]);
    });
});
