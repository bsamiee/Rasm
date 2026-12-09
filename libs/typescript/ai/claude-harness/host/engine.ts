import type { AgentCallArgs, AgentInfo, AgentStatus, EngineInterface, InvalidatableEventName, NotifyOptions, SessionMessage, ToastOptions, ToolSpec } from 'claude-code';
import { Array, ByteSize, type Data, Effect, Equivalence, Exit, Function, HashSet, Match, Option, Record, Ref, Result, Semaphore, Struct, SubscriptionRef } from 'effect';
import { HarnessError } from '#/errors';
import { HostCall } from '#/host/call';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENDED_STATUS = { pending: false, running: false, waiting: false, idle: false, completed: true, failed: true, killed: true } as const satisfies Record<AgentStatus, boolean>;
const SAME_ROWS = Record.makeEquivalence(Equivalence.strictEqual<string>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerAll = <A, R extends { readonly dispose: () => Promise<void> }>(event: 'tool.register' | 'agent.register', declarations: Record.ReadonlyRecord<string, A>, register: (name: string, declaration: A) => Promise<R>) =>
    Effect.filterMapEffect(
        Record.toEntries(declarations),
        ([key, declaration]) =>
            Effect.acquireRelease(
                HostCall.engine(event, key, () => register(key, declaration)),
                ({ dispose }) => HostCall.engine(event, key, () => dispose()).pipe(Effect.catchCause((cause) => Effect.logWarning('registration dispose failed', cause).pipe(Effect.annotateLogs({ event, name: key })))),
            ).pipe(
                Effect.map((registered) => Result.succeed([key, registered] as const)),
                Effect.catchCause((cause) => Effect.as(Effect.logWarning('registration failed', cause).pipe(Effect.annotateLogs({ event, name: key })), Result.failVoid)),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(Record.fromEntries));

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeEngine(
    $: EngineInterface,
    {
        turns,
        band,
        tools,
        agents,
    }: {
        readonly turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>;
        readonly band: Option.Option<Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>>;
        readonly tools: Record.ReadonlyRecord<string, Omit<ToolSpec, 'name'>>;
        readonly agents: Record.ReadonlyRecord<string, Omit<Parameters<EngineInterface['agent']['register']>[0], 'name'> & { readonly isOffered: boolean }>;
    },
) {
    const appendUserMessage = (text: string, agent: Option.Option<string>) =>
        Effect.asVoid(
            HostCall.engine('session.append', Option.getOrElse(agent, Function.constant('main')), { run: () => $.session.append({ message: { type: 'user', content: [{ type: 'text', text }] }, ...Option.match(agent, { onNone: () => ({}), onSome: (agentId) => ({ agentId }) }) }), refusal: Struct.get('deny') }),
        );
    const isRunning = (agent: Option.Option<string>) => turns.pipe(SubscriptionRef.get, Effect.map(HashSet.has(agent)));
    return Effect.gen(function* () {
        const [bandPermits, notifyPermits] = yield* Effect.all([Semaphore.make(1), Semaphore.make(1)]);
        const notify = (key: string, text: Option.Option<string>, options?: Omit<NotifyOptions, 'key'>) =>
            Option.match(text, {
                onNone: () => Effect.asVoid(HostCall.engine('ui.cancelNotify', key, () => $.ui.cancelNotify(key))),
                onSome: (body) =>
                    HostCall.engine('ui.notify', key, () => $.ui.notify(body, { ...options, key })).pipe(
                        Effect.filterOrElse(
                            (sent) => sent.isSent,
                            ({ reason }) => Effect.log('notification skipped').pipe(Effect.annotateLogs({ key, reason })),
                        ),
                        Effect.asVoid,
                    ),
            }).pipe(Semaphore.withPermit(notifyPermits));
        yield* band.pipe(
            Option.map((rows) =>
                Effect.addFinalizer(() =>
                    Effect.gen(function* () {
                        const groups = Record.values(yield* Ref.getAndSet(rows, {}));
                        yield* Effect.sync(() => $.ui.invalidate('ui.render')).pipe(Effect.andThen(Effect.forEach(Array.dedupe(groups.flatMap(Record.keys)), (key) => Effect.exit(notify(key, Option.none())))), Effect.flatMap(Exit.asVoidAll), Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(groups))));
                    }).pipe(
                        Effect.uninterruptible,
                        Semaphore.withPermit(bandPermits),
                        Effect.catchCause((cause) => Effect.logWarning('band clear failed', cause)),
                    ),
                ),
            ),
            Effect.transposeOption,
        );
        const [registeredTools, registeredAgents] = yield* Effect.all(
            [
                registerAll('tool.register', tools, (name, spec) => $.tool.register({ ...spec, name })).pipe(Effect.map(Record.map(Struct.get('tool')))),
                registerAll('agent.register', agents, (name, declaration) => $.agent.register({ ...Struct.omit(declaration, ['isOffered']), name })).pipe(Effect.map(Record.map(Struct.get('agent')))),
            ],
            { concurrency: 'unbounded' },
        );
        return {
            deliver: (
                delivery: Data.TaggedEnum<{
                    Toast: { readonly text: Option.Option<string>; readonly options?: ToastOptions };
                    Notification: { readonly key: string; readonly text: Option.Option<string>; readonly options?: Omit<NotifyOptions, 'key'> };
                    Band: { readonly group: string; readonly rows: Record.ReadonlyRecord<string, string> };
                    Message: { readonly text: string; readonly agent: Option.Option<string> };
                    Note: { readonly text: string; readonly agent: Option.Option<string> };
                }>,
            ) =>
                Match.valueTags(delivery, {
                    Toast: ({ text, options }) => Effect.sync(() => $.ui.toast(Option.getOrUndefined(text), options)),
                    Notification: ({ key, text, options }) => notify(key, text, options),
                    Band: Effect.fnUntraced(
                        function* ({ group, rows }) {
                            const held = yield* Effect.fromOption(band, () => HarnessError.of({ _tag: 'Unconfigured' }, `band group ${group}`));
                            const shown = yield* Ref.get(held);
                            const previous = shown[group] ?? {};
                            yield* Ref.set(held, Record.isEmptyReadonlyRecord(rows) ? Record.remove(shown, group) : Record.set(shown, group, rows));
                            yield* Effect.when(
                                Effect.sync(() => $.ui.invalidate('ui.render')),
                                Effect.succeed(!SAME_ROWS(rows, previous)),
                            );
                            yield* Exit.asVoidAll(yield* Effect.forEach(Record.keys(Record.difference(rows, previous)), (key) => Effect.exit(notify(key, Record.get(rows, key)))));
                        },
                        Effect.uninterruptible,
                        Semaphore.withPermit(bandPermits),
                    ),
                    Note: ({ text, agent }) => appendUserMessage(text, agent),
                    Message: ({ text, agent }) =>
                        isRunning(agent).pipe(
                            Effect.flatMap((running) =>
                                running
                                    ? appendUserMessage(text, agent)
                                    : Option.match(agent, {
                                          onSome: (agentId) => Effect.asVoid(HostCall.engine('session.send', agentId, { run: () => $.session.send({ to: { agentId }, text }), refusal: Struct.get('reason') })),
                                          onNone: () => Effect.asVoid(HostCall.engine('prompt.submit', 'main', { run: () => $.prompt.submit({ text }), refusal: Struct.get('drop') })),
                                      }),
                            ),
                        ),
                }),
            invalidate: (event: InvalidatableEventName, loop?: Parameters<EngineInterface['ui']['invalidate']>[1]) => Effect.sync(() => $.ui.invalidate(event, loop)),
            compile: (bytes: Uint8Array) => HostCall.engine('wasm.compile', ByteSize.format(ByteSize.bytes(bytes.byteLength)), () => $.wasm.compile(bytes)),
            callTool: (args: AgentCallArgs) => HostCall.engine('agent.call', args.tool, (signal) => $.agent.call(args, { signal })),
            id: HostCall.engine('session.id', 'session', () => $.session.id()),
            cwd: HostCall.engine('session.cwd', 'session', () => $.session.cwd()),
            root: HostCall.engine('session.root', 'session', () => $.session.root()),
            repo: HostCall.engine('session.repo', 'session', () => $.session.repo()).pipe(Effect.map(Option.fromNullOr)),
            agents: Effect.map(
                HostCall.engine('agent.list', 'session', () => $.agent.list()),
                (listed): Record.ReadonlyRecord<string, AgentInfo> =>
                    Record.fromIterableBy(
                        listed.values().filter((info) => !ENDED_STATUS[info.status]),
                        Struct.get('id'),
                    ),
            ),
            limits: HostCall.engine('agent.limits', 'session', () => $.agent.limits()),
            messages: Effect.fnUntraced(function* (agent: Option.Option<string>): Effect.fn.Return<readonly SessionMessage[], HarnessError> {
                const subject = Option.getOrElse(agent, Function.constant('main'));
                const read = yield* HostCall.engine('session.messages', subject, () => Option.match(agent, { onNone: () => $.session.messages(), onSome: (agentId) => $.session.messages({ agentId }) }));
                return Array.isArray(read) ? read : yield* HarnessError.of({ _tag: 'Refused', event: 'session.messages', ...(read.deny === '' ? {} : { detail: read.deny }) }, subject, read);
            }),
            isRunning,
            turns: SubscriptionRef.changes(turns),
            plugin: { name: $.plugin.name, root: $.plugin.root, tools: registeredTools, agents: registeredAgents },
        };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeEngine };
