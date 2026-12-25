import { AsyncLocalStorage } from 'node:async_hooks';
import childProcess, { type SpawnOptions } from 'node:child_process';
import { once } from 'node:events';
import { appendFileSync, closeSync, openSync, readFileSync } from 'node:fs';
import { createRequire, syncBuiltinESMExports } from 'node:module';
import { connect } from 'node:net';
import os, { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import process, { platform } from 'node:process';
import { Writable } from 'node:stream';
import { workspaceRoot } from '@nx/devkit';
import { resetWorkspaceContext } from '@nx/devkit/internal';
import { Array, Console, DateTime, Duration, Effect, Predicate, Record, UndefinedOr } from 'effect';
import { aroundEach, inject, vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const CHECKOUT = workspaceRoot;
const HOME = homedir();
const TEMP = tmpdir();
const LIMIT = Duration.toMillis('2 minutes');
const LAUNCHER = /^(?:BOATPARTY_HAND_BACK|CALLER_PLATFORM|CI|FORCE_COLOR|GITHUB_ACTIONS|INIT_CWD|NODE_PATH|NO_COLOR|PNPM_PACKAGE_NAME|VIRTUAL_ENV|(?:NX|npm|pnpm_config)_.*)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Variables = Readonly<Record<string, string | undefined>>;
type Scope = { readonly root: string; readonly environment: NodeJS.ProcessEnv; readonly started: number; readonly output?: string; readonly printing?: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const cases = new AsyncLocalStorage<Scope>();

const state = (environment: NodeJS.ProcessEnv, variables: Variables) => {
    Record.toEntries(variables).forEach(([name, value]) =>
        UndefinedOr.match(value, {
            onUndefined: () => {
                Reflect.deleteProperty(environment, name);
            },
            onDefined: (defined) => {
                Object.assign(environment, { [name]: defined });
            },
        }),
    );
    return environment;
};

const ambient = state(
    process.env,
    Record.map(
        Record.filter({ ...process.env }, (_, name) => LAUNCHER.test(name)),
        () => undefined,
    ),
);
const file: Scope = { root: CHECKOUT, environment: ambient, started: 0 };
const current = () => cases.getStore() ?? file;

const CaseScope = {
    current,
    enter: (root: string, variables: Variables) => {
        const scope = current();
        state(scope.environment, variables);
        Object.assign(scope, { root });
    },
    at: (root: string, variables: Variables): Scope => {
        const scope = current();
        return scope.root === root ? scope : { ...scope, root, environment: state({ ...scope.environment }, variables) };
    },
    operate: <A>(scope: Scope, operation: () => Promise<A>): Promise<A> =>
        cases.run(scope, () => {
            resetWorkspaceContext();
            return operation().finally(resetWorkspaceContext);
        }),
    print: <A>(scope: Scope, operation: () => Promise<A>): Promise<A> => {
        const printing = UndefinedOr.map(scope.output, (output) => openSync(output, 'a'));
        return CaseScope.operate({ ...scope, ...(printing !== undefined && { printing }) }, operation).finally(() => {
            UndefinedOr.map(printing, closeSync);
        });
    },
    printed: ({ output }: Scope): string => UndefinedOr.match(output, { onUndefined: () => '', onDefined: (at) => readFileSync(at, { encoding: 'utf-8', flag: 'a+' }) }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const getter = (name: string, get: () => unknown) => ({ [name]: { configurable: true, enumerable: true, get } });
Object.defineProperties(
    process,
    getter('env', () => current().environment),
);
Object.defineProperties(
    createRequire(import.meta.url)('nx/src/utils/workspace-root'),
    getter('workspaceRoot', () => cases.getStore()?.root ?? CHECKOUT),
);

const { spawn } = childProcess;
const redirect = (options: SpawnOptions, printing: number): SpawnOptions => ({ ...options, stdio: Array.map(Array.isArray(options.stdio) ? options.stdio : Array.replicate(options.stdio, 3), (target, index) => (target === 'inherit' && index > 0 ? printing : target)) });
Object.assign(childProcess, { spawn: (program: string, args: readonly string[], options: SpawnOptions = {}) => spawn(program, args, UndefinedOr.match(current().printing, { onUndefined: () => options, onDefined: (printing) => redirect(options, printing) })) });
Object.assign(os, { homedir: () => process.env[platform === 'win32' ? 'USERPROFILE' : 'HOME'] ?? HOME, tmpdir: () => process.env['TMPDIR'] ?? TEMP });
syncBuiltinESMExports();

const streams: readonly unknown[] = [process.stdout, process.stderr, Reflect.get(console, '_stdout'), Reflect.get(console, '_stderr')];
streams
    .filter((stream) => stream instanceof Writable)
    .forEach((stream) => {
        const write = stream.write.bind(stream);
        Object.assign(stream, {
            write: (chunk: string | Uint8Array, ...rest: readonly unknown[]): boolean =>
                UndefinedOr.match(current().printing, {
                    onUndefined: () => Reflect.apply(write, stream, [chunk, ...rest]) === true,
                    onDefined: (printing) => {
                        appendFileSync(printing, chunk);
                        rest.filter((each): each is () => void => Predicate.isFunction(each)).forEach((done) => {
                            done();
                        });
                        return true;
                    },
                }),
        });
    });

Object.assign(vi, {
    stubEnv: (name: string, value: string | undefined) => {
        state(process.env, { [name]: value });
        return vi;
    },
});

vi.setConfig({ testTimeout: LIMIT, hookTimeout: LIMIT });

aroundEach(async (attempt, { onTestFailed, task }) => {
    const turn = UndefinedOr.map(inject('nxTools'), ({ turns }) => connect(turns));
    await UndefinedOr.map(turn, (socket) => once(socket, 'data'));
    const scope = { root: file.root, environment: { ...ambient }, started: DateTime.toEpochMillis(DateTime.nowUnsafe()), output: join(os.tmpdir(), `${task.id}.log`) };
    onTestFailed(() => Effect.runPromise(Console.log(CaseScope.printed(scope))));
    await cases.run(scope, attempt).finally(() => {
        turn?.destroy();
    });
}, 0);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CaseScope };
