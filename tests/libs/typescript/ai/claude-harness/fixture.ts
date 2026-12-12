import { makeEngine } from '@rasm/claude-harness/host/engine';
import type { EngineInterface, ModelCompleteResult, StoreCondition, StoreDeleteResult, StoreRead, StoreSetResult } from 'claude-code';
import { Array, Effect, FiberSet, Function, HashSet, MutableRef, Number, Option, Record, Ref, SubscriptionRef } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unconfigured = (): never => {
    throw new Error('Unconfigured fixture operation');
};

const defaultSession = {
    messages: unconfigured,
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

const HarnessFixture = {
    host: (nouns: { readonly [K in keyof EngineInterface]?: Partial<EngineInterface[K]> } = {}): EngineInterface => ({
        plugin: { name: 'sample', root: '/fixture', ...nouns.plugin },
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
        session: { ...defaultSession, ...nouns.session },
        turn: { abort: unconfigured, ...nouns.turn },
        prompt: { submit: unconfigured, read: unconfigured, media: unconfigured, fill: unconfigured, paint: unconfigured, suggest: unconfigured, compose: unconfigured, ...nouns.prompt },
        tool: { list: unconfigured, call: unconfigured, check: unconfigured, register: unconfigured, ...nouns.tool },
        command: { list: unconfigured, run: unconfigured, register: unconfigured, ...nouns.command },
        config: { list: unconfigured, set: unconfigured, ...nouns.config },
        telemetry: { log: unconfigured, mark: unconfigured, ...nouns.telemetry },
        agent: { spawn: unconfigured, call: unconfigured, list: unconfigured, limits: unconfigured, register: unconfigured, ...nouns.agent },
        fs: { read: unconfigured, write: unconfigured, remove: unconfigured, rename: unconfigured, copy: unconfigured, list: unconfigured, exists: unconfigured, stat: unconfigured, ancestors: unconfigured, ...nouns.fs },
        store: { get: unconfigured, set: unconfigured, delete: unconfigured, keys: unconfigured, ...nouns.store },
        state: { get: unconfigured, set: unconfigured, ...nouns.state },
        clock: { now: unconfigured, sleep: unconfigured, after: unconfigured, every: unconfigured, ...nouns.clock },
        http: { fetch: unconfigured, stream: unconfigured, ...nouns.http },
        process: { run: unconfigured, spawn: unconfigured, hookEnv: () => Promise.resolve({}), open: unconfigured, send: unconfigured, end: unconfigured, read: unconfigured, signal: unconfigured, close: unconfigured, ...nouns.process },
        settings: { read: unconfigured, ...nouns.settings },
        env: { get: unconfigured, set: unconfigured, ...nouns.env },
        vcs: { detect: unconfigured, diff: unconfigured, isolate: unconfigured, list: unconfigured, status: unconfigured, release: unconfigured, ...nouns.vcs },
        wasm: { compile: unconfigured, ...nouns.wasm },
    }),
    store: (initial: Readonly<Record<string, StoreRead>> = {}) => {
        const entries = new Map(Record.toEntries(initial));
        const sequence = MutableRef.make(Math.max(0, ...Array.map(Record.values(initial), ({ version }) => version)));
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
            const current = read(key);
            const isSet = options === undefined || current.version === options.ifVersion;
            const version = isSet ? put(key, value) : current.version;
            return Promise.resolve(options === undefined ? undefined : { isSet, version });
        }
        function remove(key: string): Promise<void>;
        function remove(key: string, options: StoreCondition): Promise<StoreDeleteResult>;
        function remove(key: string, options?: StoreCondition): Promise<void | StoreDeleteResult> {
            const current = read(key);
            const isDeleted = options === undefined || current.version === options.ifVersion;
            const target = isDeleted ? Option.some(key) : Option.none();
            if (Option.isSome(target)) {
                entries.delete(target.value);
            }
            return Promise.resolve(options === undefined ? undefined : { isDeleted, version: isDeleted ? 0 : current.version });
        }
        const noun = { get, set, delete: remove, keys: () => Promise.resolve([...entries.keys()]) } satisfies EngineInterface['store'];
        return { read, put, noun };
    },
    answer: (text: string, isSchemaApplied = false): ModelCompleteResult => ({
        isAnswered: true,
        text,
        isSchemaApplied,
        model: 'sample-model',
        usage: { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 },
    }),
    engine: Effect.fnUntraced(function* ($: EngineInterface, agentCompletions?: Parameters<typeof makeEngine>[1]['agentCompletions']) {
        const turns = yield* SubscriptionRef.make(HashSet.empty<Option.Option<string>>());
        const band = yield* Ref.make<Readonly<Record<string, Readonly<Record<string, string>>>>>({});
        const background = yield* FiberSet.make<unknown, never>();
        const completions = agentCompletions ?? { waiters: new Map(), early: new Map(), inFlightSpawns: MutableRef.make(0) };
        const service = yield* makeEngine($, { turns, band: Option.some(band), background, agentCompletions: completions, tools: {}, agents: {}, commands: {} });
        return { service, turns, band, agentCompletions: completions, background };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HarnessFixture };
