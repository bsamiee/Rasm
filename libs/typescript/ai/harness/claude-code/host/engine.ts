import type { AgentCallArgs, AgentInfo, AgentStatus, EngineInterface, InvalidatableEventName, NotifyOptions, SessionMessage, ToastOptions, ToolSpec, UiFocusArgs, UiScrollArgs } from 'claude-code';
import { Array, ByteSize, type Data, Effect, Equivalence, Exit, Formatter, Function, HashSet, Match, Option, PlatformError, Record, Ref, Result, Semaphore, Struct, SubscriptionRef } from 'effect';
import { call } from '#/host/call';
import type { Agent } from '#/mod';

// --- [TYPES] ---------------------------------------------------------------------------

type Delivery = Data.TaggedEnum<{
    Toast: { readonly text: Option.Option<string>; readonly options?: ToastOptions };
    Notification: { readonly key: string; readonly text: Option.Option<string>; readonly options?: Omit<NotifyOptions, 'key'> };
    Band: { readonly group: string; readonly rows: Record.ReadonlyRecord<string, string> };
    Message: { readonly text: string; readonly agent: Option.Option<string> };
    Note: { readonly text: string; readonly agent: Option.Option<string> };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENDED_STATUS = { pending: false, running: false, waiting: false, idle: false, completed: true, failed: true, killed: true } as const satisfies Record<AgentStatus, boolean>;
const SAME_ROWS = Record.makeEquivalence(Equivalence.strictEqual<string>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerOne =
    <A, R extends { readonly dispose: () => Promise<void> }>(event: 'tool.register' | 'agent.register', register: (name: string, declaration: A) => Promise<R>, nameOf: (registered: R) => string) =>
    ([key, declaration]: readonly [string, A]) =>
        Effect.acquireRelease(
            call(event, key, () => register(key, declaration)),
            ({ dispose }) => call(event, key, () => dispose()).pipe(Effect.catchCause((cause) => Effect.logWarning('registration dispose failed', cause).pipe(Effect.annotateLogs({ event, name: key })))),
        ).pipe(
            Effect.map((registered) => Result.succeed([key, nameOf(registered)] as const)),
            Effect.catchCause((cause) => Effect.as(Effect.logWarning('registration failed', cause).pipe(Effect.annotateLogs({ event, name: key })), Result.failVoid)),
        );
const registerAll = <A, R extends { readonly dispose: () => Promise<void> }>(event: 'tool.register' | 'agent.register', declarations: Record.ReadonlyRecord<string, A>, register: (name: string, declaration: A) => Promise<R>, nameOf: (registered: R) => string) =>
    Effect.filterMapEffect(Record.toEntries(declarations), registerOne(event, register, nameOf), { concurrency: 'unbounded' }).pipe(Effect.map(Record.fromEntries));

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeEngine(
    $: EngineInterface,
    turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>,
    band: Option.Option<Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>>,
    tools: Record.ReadonlyRecord<string, Omit<ToolSpec, 'name'>>,
    agents: Record.ReadonlyRecord<string, Agent>,
) {
    const bandPermits = Semaphore.makeUnsafe(1);
    const notifyPermits = Semaphore.makeUnsafe(1);
    const notify = Effect.fnUntraced(function* (key: string, text: Option.Option<string>, options?: Omit<NotifyOptions, 'key'>) {
        if (Option.isNone(text)) {
            yield* call('ui.cancelNotify', key, () => $.ui.cancelNotify(key));
            return;
        }
        const sent = yield* call('ui.notify', key, () => $.ui.notify(text.value, { ...options, key }));
        if (!sent.isSent) {
            yield* Effect.log('notification skipped').pipe(Effect.annotateLogs({ key, reason: sent.reason }));
        }
    }, Semaphore.withPermit(notifyPermits));
    const appendUserMessage = (text: string, agent: Option.Option<string>) => {
        const target = Option.getOrUndefined(Option.map(agent, (agentId) => ({ agentId })));
        return Effect.asVoid(call('session.append', Option.getOrElse(agent, Function.constant('main')), () => $.session.append({ message: { type: 'user', content: [{ type: 'text', text }] }, ...target }), Struct.get('deny')));
    };
    const updateBand = (group: string, shown: Record.ReadonlyRecord<string, string>) =>
        Effect.fromOption(band, () => PlatformError.badArgument({ module: 'Engine', method: 'deliver', description: `band not configured, group ${group}` })).pipe(
            Effect.flatMap(
                Effect.fnUntraced(
                    function* (rows) {
                        const [changed, updated] = yield* Ref.modify(rows, (held) => {
                            const previous = held[group] ?? {};
                            const next = Record.isEmptyReadonlyRecord(shown) ? Record.remove(held, group) : Record.set(held, group, shown);
                            return [[Record.keys(Record.difference(shown, previous)), !SAME_ROWS(shown, previous)] as const, next] as const;
                        });
                        if (updated) {
                            yield* Effect.sync(() => $.ui.invalidate('ui.render'));
                        }
                        const results = yield* Effect.forEach(changed, (key) => Effect.exit(notify(key, Record.get(shown, key))));
                        yield* Exit.asVoidAll(results);
                    },
                    Effect.uninterruptible,
                    Semaphore.withPermit(bandPermits),
                ),
            ),
        );
    const clearBand = Effect.fnUntraced(
        function* (rows: Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>) {
            const held = yield* Ref.getAndSet(rows, {});
            const groups = Record.values(held);
            if (Array.isReadonlyArrayEmpty(groups)) {
                return;
            }
            yield* Effect.sync(() => $.ui.invalidate('ui.render'));
            const keys = Array.dedupe(groups.flatMap(Record.keys));
            const results = yield* Effect.forEach(keys, (key) => Effect.exit(notify(key, Option.none())));
            yield* Exit.asVoidAll(results);
        },
        Effect.uninterruptible,
        Semaphore.withPermit(bandPermits),
        Effect.catchCause((cause) => Effect.logWarning('band clear failed', cause)),
    );
    const isRunning = (agent: Option.Option<string>) => Effect.map(SubscriptionRef.get(turns), HashSet.has(agent));
    const sendMessage = Effect.fnUntraced(function* (text: string, agent: Option.Option<string>) {
        if (yield* isRunning(agent)) {
            return yield* appendUserMessage(text, agent);
        }
        if (Option.isSome(agent)) {
            yield* call('session.send', agent.value, () => $.session.send({ to: { agentId: agent.value }, text }), Struct.get('reason'));
            return;
        }
        yield* call('prompt.submit', 'main', () => $.prompt.submit({ text }), Struct.get('drop'));
    });
    const deliver = (delivery: Delivery) =>
        Match.valueTags(delivery, {
            Toast: ({ text, options }) => Effect.sync(() => $.ui.toast(Option.getOrUndefined(text), options)),
            Notification: ({ key, text, options }) => notify(key, text, options),
            Band: ({ group, rows }) => updateBand(group, rows),
            Note: ({ text, agent }) => appendUserMessage(text, agent),
            Message: ({ text, agent }) => sendMessage(text, agent),
        });
    const messages = Effect.fnUntraced(function* (agent: Option.Option<string>): Effect.fn.Return<readonly SessionMessage[], PlatformError.PlatformError> {
        const subject = Option.getOrElse(agent, Function.constant('main'));
        const read = yield* call('session.messages', subject, () => (Option.isSome(agent) ? $.session.messages({ agentId: agent.value }) : $.session.messages()));
        return Array.isArray(read) ? read : yield* PlatformError.systemError({ _tag: 'Unknown', module: 'session', method: 'messages', pathOrDescriptor: subject, description: read.deny === '' ? Formatter.format(read) : read.deny, cause: read });
    });
    const agentsList = Effect.map(
        call('agent.list', 'session', () => $.agent.list()),
        (listed): Record.ReadonlyRecord<string, AgentInfo> =>
            Record.fromIterableBy(
                listed.values().filter((info) => !ENDED_STATUS[info.status]),
                Struct.get('id'),
            ),
    );
    const members = {
        deliver,
        invalidate: (event: InvalidatableEventName, loop?: Parameters<EngineInterface['ui']['invalidate']>[1]) => Effect.sync(() => $.ui.invalidate(event, loop)),
        compile: (bytes: Uint8Array) => call('wasm.compile', ByteSize.format(ByteSize.bytes(bytes.byteLength)), () => $.wasm.compile(bytes)),
        focus: (args: UiFocusArgs) => Effect.asVoid(call('ui.focus', args.key, () => $.ui.focus(args), Struct.get('deny'))),
        scroll: (args: UiScrollArgs) => Effect.asVoid(call('ui.scroll', args.in ?? Formatter.format(args.to), () => $.ui.scroll(args), Struct.get('deny'))),
        callTool: (args: AgentCallArgs) => call('agent.call', args.tool, (signal) => $.agent.call(args, { signal })),
        id: call('session.id', 'session', () => $.session.id()),
        cwd: call('session.cwd', 'session', () => $.session.cwd()),
        root: call('session.root', 'session', () => $.session.root()),
        repo: call('session.repo', 'session', () => $.session.repo()).pipe(Effect.map(Option.fromNullOr)),
        agents: agentsList,
        limits: call('agent.limits', 'session', () => $.agent.limits()),
        messages,
        isRunning,
        turns: SubscriptionRef.changes(turns),
    };
    const registerTool = (name: string, spec: Omit<ToolSpec, 'name'>) => $.tool.register({ ...spec, name });
    const registerAgent = (name: string, { isOffered: _isOffered, ...spec }: Agent) => $.agent.register({ ...spec, name });
    return Effect.gen(function* () {
        if (Option.isSome(band)) {
            const rows = band.value;
            yield* Effect.addFinalizer(() => clearBand(rows));
        }
        const [registeredTools, registeredAgents] = yield* Effect.all([registerAll('tool.register', tools, registerTool, Struct.get('tool')), registerAll('agent.register', agents, registerAgent, Struct.get('agent'))], { concurrency: 'unbounded' });
        return { ...members, plugin: { name: $.plugin.name, root: $.plugin.root, tools: registeredTools, agents: registeredAgents } };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeEngine };
