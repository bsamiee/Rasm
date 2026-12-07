import type { AgentCallArgs, AgentInfo, AgentStatus, EngineInterface, InvalidatableEventName, NotifyOptions, SessionMessage, ToastOptions, ToolSpec } from 'claude-code';
import { Array, ByteSize, Context, Data, Effect, Equivalence, Exit, Formatter, Function, HashSet, Match, Option, PlatformError, Record, Ref, Result, Semaphore, Struct, SubscriptionRef } from 'effect';
import { call } from '#/host/call';

// --- [TYPES] ---------------------------------------------------------------------------

type AgentSpec = Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> & { readonly isOffered: boolean };
type TurnsRef = SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>;
type BandRowsRef = Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>;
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

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine>()('@rasm/claude-harness/engine', {
    make: ($: EngineInterface, turns: TurnsRef, band: Option.Option<BandRowsRef>, tools: Record.ReadonlyRecord<string, Omit<ToolSpec, 'name'>>, agents: Record.ReadonlyRecord<string, AgentSpec>) => {
        const bandPermits = Semaphore.makeUnsafe(1);
        const notifyPermits = Semaphore.makeUnsafe(1);
        const notify = (key: string, text: Option.Option<string>, options?: Omit<NotifyOptions, 'key'>) =>
            Option.match(text, {
                onNone: () => call('ui.cancelNotify', key, () => $.ui.cancelNotify(key)),
                onSome: (body) =>
                    Effect.flatMap(
                        call('ui.notify', key, () => $.ui.notify(body, { ...options, key })),
                        (sent) => (sent.isSent ? Effect.void : Effect.log('notification skipped').pipe(Effect.annotateLogs({ key, reason: sent.reason }))),
                    ),
            }).pipe(Effect.asVoid, Semaphore.withPermit(notifyPermits));
        const appendUserMessage = (text: string, agent: Option.Option<string>) =>
            Effect.asVoid(call('session.append', Option.getOrElse(agent, Function.constant('main')), () => $.session.append({ message: { type: 'user', content: [{ type: 'text', text }] }, ...Option.match(agent, { onNone: () => ({}), onSome: (agentId) => ({ agentId }) }) }), Struct.get('deny')));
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
                            yield* updated ? Effect.sync(() => $.ui.invalidate('ui.render')) : Effect.void;
                            yield* Exit.asVoidAll(yield* Effect.forEach(changed, (key) => Effect.exit(notify(key, Record.get(shown, key)))));
                        },
                        Effect.uninterruptible,
                        Semaphore.withPermit(bandPermits),
                    ),
                ),
            );
        const clearBand = Effect.fnUntraced(
            function* (rows: BandRowsRef) {
                yield* Array.match(Record.values(yield* Ref.getAndSet(rows, {})), {
                    onEmpty: () => Effect.void,
                    onNonEmpty: (groups) => Effect.sync(() => $.ui.invalidate('ui.render')).pipe(Effect.andThen(Effect.forEach(Array.dedupe(groups.flatMap(Record.keys)), (key) => Effect.exit(notify(key, Option.none())))), Effect.flatMap(Exit.asVoidAll)),
                });
            },
            Effect.uninterruptible,
            Semaphore.withPermit(bandPermits),
            Effect.catchCause((cause) => Effect.logWarning('band clear failed', cause)),
        );
        const isRunning = (agent: Option.Option<string>) => turns.pipe(SubscriptionRef.get, Effect.map(HashSet.has(agent)));
        const sendMessage = Effect.fnUntraced(function* (text: string, agent: Option.Option<string>) {
            yield* (yield* isRunning(agent))
                ? appendUserMessage(text, agent)
                : Option.match(agent, {
                      onSome: (agentId) => Effect.asVoid(call('session.send', agentId, () => $.session.send({ to: { agentId }, text }), Struct.get('reason'))),
                      onNone: () => Effect.asVoid(call('prompt.submit', 'main', () => $.prompt.submit({ text }), Struct.get('drop'))),
                  });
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
            const read = yield* call('session.messages', subject, () => Option.match(agent, { onNone: () => $.session.messages(), onSome: (agentId) => $.session.messages({ agentId }) }));
            return Array.isArray(read) ? read : yield* PlatformError.systemError({ _tag: 'Unknown', module: 'session', method: 'messages', pathOrDescriptor: subject, description: read.deny === '' ? Formatter.format(read) : read.deny, cause: read });
        });
        const members = {
            deliver,
            invalidate: (event: InvalidatableEventName, loop?: Parameters<EngineInterface['ui']['invalidate']>[1]) => Effect.sync(() => $.ui.invalidate(event, loop)),
            compile: (bytes: Uint8Array) => call('wasm.compile', ByteSize.format(ByteSize.bytes(bytes.byteLength)), () => $.wasm.compile(bytes)),
            callTool: (args: AgentCallArgs) => call('agent.call', args.tool, (signal) => $.agent.call(args, { signal })),
            id: call('session.id', 'session', () => $.session.id()),
            cwd: call('session.cwd', 'session', () => $.session.cwd()),
            root: call('session.root', 'session', () => $.session.root()),
            repo: call('session.repo', 'session', () => $.session.repo()).pipe(Effect.map(Option.fromNullOr)),
            agents: Effect.map(
                call('agent.list', 'session', () => $.agent.list()),
                (listed): Record.ReadonlyRecord<string, AgentInfo> =>
                    Record.fromIterableBy(
                        listed.values().filter((info) => !ENDED_STATUS[info.status]),
                        Struct.get('id'),
                    ),
            ),
            limits: call('agent.limits', 'session', () => $.agent.limits()),
            messages,
            isRunning,
            turns: SubscriptionRef.changes(turns),
        };
        return Effect.gen(function* () {
            yield* Option.match(band, { onNone: () => Effect.void, onSome: (rows) => Effect.addFinalizer(() => clearBand(rows)) });
            const [registeredTools, registeredAgents] = yield* Effect.all(
                [registerAll('tool.register', tools, (name, spec) => $.tool.register({ ...spec, name }), Struct.get('tool')), registerAll('agent.register', agents, (name, { isOffered: _isOffered, ...spec }) => $.agent.register({ ...spec, name }), Struct.get('agent'))],
                { concurrency: 'unbounded' },
            );
            return { ...members, plugin: { name: $.plugin.name, root: $.plugin.root, tools: registeredTools, agents: registeredAgents } };
        });
    },
}) {
    static readonly Delivery = Data.taggedEnum<Delivery>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerAll = <A, R extends { readonly dispose: () => Promise<void> }>(event: 'tool.register' | 'agent.register', declarations: Record.ReadonlyRecord<string, A>, register: (name: string, declaration: A) => Promise<R>, nameOf: (registered: R) => string) =>
    Effect.filterMapEffect(
        Record.toEntries(declarations),
        ([key, declaration]) =>
            Effect.acquireRelease(
                call(event, key, () => register(key, declaration)),
                ({ dispose }) => call(event, key, () => dispose()).pipe(Effect.catchCause((cause) => Effect.logWarning('registration dispose failed', cause).pipe(Effect.annotateLogs({ event, name: key })))),
            ).pipe(
                Effect.map((registered) => Result.succeed([key, nameOf(registered)] as const)),
                Effect.catchCause((cause) => Effect.as(Effect.logWarning('registration failed', cause).pipe(Effect.annotateLogs({ event, name: key })), Result.failVoid)),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(Record.fromEntries));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine };
