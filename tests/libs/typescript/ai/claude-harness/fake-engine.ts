import { makeEngine } from '@rasm/claude-harness/host/engine';
import type { Child, ChildOpenArgs, ChildPiece, EngineInterface, FsBytes, FsReadBytesOptions, FsReadOptions, FsReadTextOptions, StoreCondition, StoreDeleteResult, StoreRead, StoreSetResult } from 'claude-code';
import { Array, Effect, FiberSet, Function, HashSet, Match, MutableRef, Number, Option, Record, Ref, Schema, SubscriptionRef } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const token = Schema.decodeUnknownSync(Schema.declare((held): held is Child => typeof held === 'string' && held.startsWith('child-')));
const child = token('child-1');

// --- [OPERATIONS] ----------------------------------------------------------------------

const unconfigured = (): never => {
    throw new Error('Unconfigured fake engine operation');
};

const defaultSession = {
    cwd: unconfigured,
    root: unconfigured,
    model: unconfigured,
    turns: unconfigured,
    id: unconfigured,
    repo: unconfigured,
    surfaces: unconfigured,
    surface: unconfigured,
    usage: unconfigured,
    version: unconfigured,
    info: unconfigured,
    machine: unconfigured,
    redact: unconfigured,
    waitUntil: unconfigured,
    compact: unconfigured,
    load: unconfigured,
    send: unconfigured,
    append: unconfigured,
    authorize: unconfigured,
    identity: unconfigured,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const FakeEngine = {
    child,
    children: (reply: (argv: readonly string[]) => { readonly stdout?: string; readonly code?: number; readonly pid?: number } | Error) => {
        const opened = MutableRef.make<readonly ChildOpenArgs[]>([]);
        const pieces = new Map<Child, ArrayIterator<ChildPiece>>();
        const noun = {
            open: (args: ChildOpenArgs) =>
                Match.value(reply(args.argv)).pipe(
                    Match.when(Error.isError, (refused) => Promise.reject(refused)),
                    Match.orElse(({ stdout = '', code = 0, pid = 7 }) => {
                        const opening = token(`child-${MutableRef.get(opened).length + 1}`);
                        const chunks: readonly ChildPiece[] = [...(stdout === '' ? [] : [{ stream: 'stdout' as const, text: stdout }]), { exit: { code, signal: null } }];
                        MutableRef.update(opened, Array.append(args));
                        pieces.set(opening, chunks.values());
                        return Promise.resolve({ token: opening, pid });
                    }),
                ),
            read: ({ token: reading }: { readonly token: Child }) => Promise.resolve(Option.getOrThrow(Option.fromUndefinedOr(pieces.get(reading)?.next().value))),
            close: () => Promise.resolve(),
        } satisfies Partial<EngineInterface['process']>;
        return { opened, noun };
    },
    make: (
        nouns: { readonly [K in Exclude<keyof EngineInterface, 'fs' | 'session' | 'settings'>]?: Partial<EngineInterface[K]> } & {
            readonly session?: Omit<Partial<EngineInterface['session']>, 'messages'> & { readonly messages?: (args?: Parameters<EngineInterface['session']['messages']>[0]) => ReturnType<EngineInterface['session']['messages']> };
            readonly settings?: { readonly read?: (args?: { readonly key?: string | undefined }) => Promise<unknown> };
            readonly fs?: Omit<Partial<EngineInterface['fs']>, 'read' | 'write' | 'remove'> & {
                readonly read?: (path: string, options?: FsReadOptions) => Promise<string | FsBytes>;
                readonly write?: (path: string, data: string | FsBytes, options?: StoreCondition) => Promise<void | StoreSetResult>;
                readonly remove?: (path: string, options?: StoreCondition) => Promise<void | StoreDeleteResult>;
            };
        } = {},
    ): EngineInterface => {
        const { read = unconfigured, write = unconfigured, remove = unconfigured, ...fs } = nouns.fs ?? {};
        const { messages = unconfigured, ...session } = nouns.session ?? {};
        const setting = nouns.settings?.read ?? unconfigured;
        function readFile(path: string): Promise<string>;
        function readFile(path: string, options: FsReadBytesOptions): Promise<FsBytes>;
        function readFile(path: string, options: FsReadTextOptions): Promise<string>;
        function readFile(path: string, options: FsReadOptions): Promise<string | FsBytes>;
        function readFile(path: string, options?: FsReadOptions): Promise<string | FsBytes> {
            return read(path, options);
        }
        function writeFile(path: string, data: string | FsBytes): Promise<void>;
        function writeFile(path: string, data: string | FsBytes, options: StoreCondition): Promise<StoreSetResult>;
        function writeFile(path: string, data: string | FsBytes, options?: StoreCondition): Promise<void | StoreSetResult> {
            return write(path, data, options);
        }
        function removeFile(path: string): Promise<void>;
        function removeFile(path: string, options: StoreCondition): Promise<StoreDeleteResult>;
        function removeFile(path: string, options?: StoreCondition): Promise<void | StoreDeleteResult> {
            return remove(path, options);
        }
        function sessionMessages(): Promise<never>;
        function sessionMessages(args: Parameters<EngineInterface['session']['messages']>[0]): Promise<never>;
        function sessionMessages(args?: Parameters<EngineInterface['session']['messages']>[0]): ReturnType<EngineInterface['session']['messages']> {
            return messages(args);
        }
        function readSetting(args?: { readonly key?: string | undefined }): Promise<never>;
        function readSetting(args?: { readonly key?: string | undefined }): Promise<unknown> {
            return setting(args);
        }
        return {
            plugin: { name: 'sample', root: '/sample', ...nouns.plugin },
            ui: {
                notice: unconfigured,
                invalidate: Function.constVoid,
                blit: unconfigured,
                resolve: unconfigured,
                log: Function.constVoid,
                ask: unconfigured,
                toast: unconfigured,
                notify: unconfigured,
                cancelNotify: unconfigured,
                status: unconfigured,
                open: unconfigured,
                close: unconfigured,
                panes: unconfigured,
                place: unconfigured,
                render: unconfigured,
                scroll: unconfigured,
                focus: unconfigured,
                copy: unconfigured,
                selection: unconfigured,
                view: unconfigured,
                ...nouns.ui,
            },
            theme: { set: unconfigured, clear: unconfigured, ...nouns.theme },
            model: { complete: unconfigured, stream: unconfigured, fork: unconfigured, classify: unconfigured, ...nouns.model },
            audio: { play: unconfigured, speak: unconfigured, ...nouns.audio },
            mcp: { call: unconfigured, connect: unconfigured, ...nouns.mcp },
            session: { ...defaultSession, ...session, messages: sessionMessages },
            turn: { abort: unconfigured, ...nouns.turn },
            prompt: { submit: unconfigured, read: unconfigured, media: unconfigured, fill: unconfigured, paint: unconfigured, suggest: unconfigured, compose: unconfigured, ...nouns.prompt },
            tool: { list: unconfigured, call: unconfigured, check: unconfigured, register: unconfigured, ...nouns.tool },
            command: { list: unconfigured, run: unconfigured, register: unconfigured, ...nouns.command },
            config: { list: unconfigured, set: unconfigured, ...nouns.config },
            telemetry: { log: unconfigured, mark: unconfigured, ...nouns.telemetry },
            agent: { spawn: unconfigured, call: unconfigured, list: unconfigured, limits: unconfigured, register: unconfigured, ...nouns.agent },
            fs: { rename: unconfigured, copy: unconfigured, list: unconfigured, exists: unconfigured, stat: unconfigured, ancestors: unconfigured, ...fs, read: readFile, write: writeFile, remove: removeFile },
            store: { get: unconfigured, set: unconfigured, delete: unconfigured, keys: unconfigured, ...nouns.store },
            state: { get: unconfigured, set: unconfigured, ...nouns.state },
            clock: { now: unconfigured, sleep: unconfigured, after: unconfigured, every: unconfigured, ...nouns.clock },
            http: { fetch: unconfigured, stream: unconfigured, ...nouns.http },
            process: { run: unconfigured, spawn: unconfigured, hookEnv: () => Promise.resolve({}), open: unconfigured, send: unconfigured, end: unconfigured, read: unconfigured, signal: unconfigured, close: unconfigured, ...nouns.process },
            settings: { read: readSetting },
            env: { get: unconfigured, set: unconfigured, ...nouns.env },
            vcs: { detect: unconfigured, diff: unconfigured, isolate: unconfigured, list: unconfigured, status: unconfigured, release: unconfigured, ...nouns.vcs },
            wasm: { compile: unconfigured, ...nouns.wasm },
        };
    },
    store: (initial: Readonly<Record<string, StoreRead>> = {}, hooks: { readonly onSet?: (key: string, value: unknown, options?: StoreCondition) => unknown; readonly failSet?: boolean } = {}) => {
        const entries = new Map(Record.toEntries(initial));
        const sequence = MutableRef.make(Record.reduce(initial, 0, (maximum, { version }) => Math.max(maximum, version)));
        const read = (key: string): StoreRead => entries.get(key) ?? { version: 0, value: undefined };
        const put = (key: string, value: unknown) => {
            const version = MutableRef.updateAndGet(sequence, Number.increment);
            entries.set(key, { version, value });
            return version;
        };
        function get(key: string): Promise<unknown>;
        function get(key: string, options: { readonly isVersioned: true }): Promise<StoreRead>;
        function get(key: string, options?: { readonly isVersioned: true }): Promise<unknown> {
            return Promise.resolve(options?.isVersioned === true ? read(key) : read(key).value);
        }
        function set(key: string, value: unknown): Promise<void>;
        function set(key: string, value: unknown, options: StoreCondition): Promise<StoreSetResult>;
        function set(key: string, value: unknown, options?: StoreCondition): Promise<void | StoreSetResult> {
            hooks.onSet?.(key, value, options);
            const current = read(key);
            const isSet = options === undefined || current.version === options.ifVersion;
            const version = isSet ? put(key, value) : current.version;
            return hooks.failSet === true ? Promise.reject(new Error('store.set failed')) : Promise.resolve(options === undefined ? undefined : { isSet, version });
        }
        function remove(key: string): Promise<void>;
        function remove(key: string, options: StoreCondition): Promise<StoreDeleteResult>;
        function remove(key: string, options?: StoreCondition): Promise<void | StoreDeleteResult> {
            const current = read(key);
            const isDeleted = (options === undefined || current.version === options.ifVersion) && (entries.delete(key) || current.version === 0);
            return Promise.resolve(options === undefined ? undefined : { isDeleted, version: isDeleted ? 0 : current.version });
        }
        const noun = { get, set, delete: remove, keys: () => Promise.resolve([...entries.keys()]) } satisfies EngineInterface['store'];
        return { read, put, noun };
    },
    engine: Effect.fnUntraced(function* ($: EngineInterface, { withBand = true }: { readonly withBand?: boolean } = {}) {
        const turns = yield* SubscriptionRef.make(HashSet.empty<Option.Option<string>>());
        const band = withBand ? Option.some(yield* Ref.make<Readonly<Record<string, Readonly<Record<string, string>>>>>({})) : Option.none<Ref.Ref<Readonly<Record<string, Readonly<Record<string, string>>>>>>();
        const background = yield* FiberSet.make<unknown, never>();
        const service = yield* makeEngine($, { turns, band, background, agentCompletions: { waiters: new Map(), early: new Map(), inFlightSpawns: MutableRef.make(0) }, tools: {}, agents: {}, commands: {} });
        return { service, turns, band, background };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeEngine };
