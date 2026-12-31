import { AsyncLocalStorage } from 'node:async_hooks';
import { tracingChannel } from 'node:diagnostics_channel';
import { once } from 'node:events';
import { appendFileSync, closeSync, existsSync, openSync, readFileSync } from 'node:fs';
import { createRequire, syncBuiltinESMExports } from 'node:module';
import { connect } from 'node:net';
import os, { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import process, { platform } from 'node:process';
import { Writable } from 'node:stream';
import { workspaceRoot } from '@nx/devkit';
import { resetWorkspaceContext } from '@nx/devkit/internal';
import { Console, DateTime, Duration, Effect, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { aroundEach, inject, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Scope = { readonly root: string; readonly environment: NodeJS.ProcessEnv; readonly stubbed: Map<string, string | undefined>; readonly started: number; readonly output?: string; readonly printing?: number };
type Variables = Readonly<Record<string, string | undefined>>;

// --- [VALUES] --------------------------------------------------------------------------

const CHECKOUT = workspaceRoot;
const HOME = homedir();
const LAUNCHER = /^(?:CALLER_PLATFORM|CI|FORCE_COLOR|GITHUB_ACTIONS|INIT_CWD|NAVGAN_HAND_BACK|NODE_PATH|NO_COLOR|PNPM_PACKAGE_NAME|VIRTUAL_ENV|(?:NX|npm|pnpm_config)_.*)$/v;
const LIMIT = Duration.toMillis('2 minutes');
const TEMP = tmpdir();
const outputs = new Set<unknown>([1, 2]);

const ambient = process.env;
const cases = new AsyncLocalStorage<Scope>();
const file: Scope = { root: CHECKOUT, environment: ambient, stubbed: new Map(), started: 0 };

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        return scope.root === root ? scope : { ...scope, root, environment: state(copied(scope.environment), variables), stubbed: new Map(scope.stubbed) };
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
    printed: ({ output }: Scope) =>
        Option.fromUndefinedOr(output).pipe(
            Option.filter((path) => existsSync(path)),
            Option.map((path) => readFileSync(path, 'utf-8')),
        ),
};

const copied = (environment: NodeJS.ProcessEnv): NodeJS.ProcessEnv => new Proxy({ ...environment }, { set: (target, name, value) => Reflect.set(target, name, String(value)) });
const getter = (get: () => unknown) => ({ configurable: true, enumerable: true, get });
const isStarting = Schema.is(Schema.Struct({ options: Schema.Struct({ stdio: Schema.Array(Schema.Struct({ fd: Schema.optionalKey(Schema.Unknown) })) }) }));

const state = (environment: NodeJS.ProcessEnv, variables: Variables) => {
    Record.toEntries(variables).forEach(([name, value]) => {
        UndefinedOr.match(value, { onUndefined: () => Reflect.deleteProperty(environment, name), onDefined: (defined) => Reflect.set(environment, name, defined) });
    });
    return environment;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

Object.keys(ambient)
    .filter((name) => LAUNCHER.test(name))
    .forEach((name) => {
        Reflect.deleteProperty(ambient, name);
    });

Object.defineProperty(
    process,
    'env',
    getter(() => current().environment),
);

Object.defineProperty(
    createRequire(import.meta.url)('nx/src/utils/workspace-root'),
    'workspaceRoot',
    getter(() => cases.getStore()?.root ?? CHECKOUT),
);

tracingChannel('child_process.spawn').start.subscribe((message) => {
    UndefinedOr.map(current().printing, (fd) => isStarting(message) && Object.assign(message.options, { stdio: message.options.stdio.map((target) => (outputs.has(target.fd) ? { type: 'fd', fd } : target)) }));
});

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
        const { environment, stubbed } = current();
        stubbed.getOrInsert(name, environment[name]);
        state(environment, { [name]: value });
        return vi;
    },
    unstubAllEnvs: () => {
        const { environment, stubbed } = current();
        state(environment, Object.fromEntries(stubbed));
        stubbed.clear();
        return vi;
    },
});

vi.setConfig({ testTimeout: LIMIT, hookTimeout: LIMIT });

aroundEach(async (attempt, { onTestFailed, task }) => {
    const turn = UndefinedOr.map(inject('nxTools'), ({ turns }) => connect(turns));
    await UndefinedOr.map(turn, (socket) => once(socket, 'data'));
    const scope = { root: file.root, environment: copied(ambient), stubbed: new Map(), started: DateTime.toEpochMillis(DateTime.nowUnsafe()), output: join(os.tmpdir(), `${task.id}.log`) };
    onTestFailed(() => Effect.runPromise(Option.match(CaseScope.printed(scope), { onNone: () => Effect.void, onSome: (text) => Console.log(text) })));
    await cases.run(scope, attempt).finally(() => {
        turn?.destroy();
    });
}, 0);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CaseScope };
