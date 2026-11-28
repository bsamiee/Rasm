import type { AgentCallArgs, AgentInfo, AgentStatus, EngineInterface, HttpInit, InvalidatableEventName, SessionMessage, UiFocusArgs, UiScrollArgs } from 'claude-code';
import { Array, ByteSize, Effect, Formatter, HashSet, Match, Option, PlatformError, Record, Ref, Result, Semaphore, Struct, SubscriptionRef } from 'effect';
import type { Agent, Tool } from '#/host/mod';
import { call } from '#/host/platform';
import { Notice } from '#/session/engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENDED = { pending: false, running: false, waiting: false, idle: false, completed: true, failed: true, killed: true } as const satisfies Record<AgentStatus, boolean>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerAll = <A>(event: 'tool.register' | 'agent.register', declarations: Record.ReadonlyRecord<string, A>, register: (name: string, declaration: A) => Promise<string>) =>
    Effect.map(
        Effect.filterMapEffect(Record.toEntries(declarations), ([key, declaration]) =>
            call(event, key, () => register(key, declaration)).pipe(
                Effect.map((full) => Result.succeed([key, full] as const)),
                Effect.catchCause((cause) => Effect.as(Effect.logWarning('register failed', cause).pipe(Effect.annotateLogs({ event, name: key })), Result.failVoid)),
            ),
        ),
        Record.fromEntries,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeEngine($: EngineInterface, turns: SubscriptionRef.SubscriptionRef<HashSet.HashSet<Option.Option<string>>>, band: Option.Option<Ref.Ref<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>>>) {
    const permits = Semaphore.makeUnsafe(1);
    const notify = (key: string, text: Option.Option<string>) =>
        Option.match(text, {
            onNone: () => Effect.asVoid(call('ui.cancelNotify', key, () => $.ui.cancelNotify(key))),
            onSome: (body) =>
                Effect.flatMap(
                    call('ui.notify', key, () => $.ui.notify(body, { key })),
                    (sent) => (sent.isSent ? Effect.void : Effect.log('notification not sent').pipe(Effect.annotateLogs({ key, reason: sent.reason }))),
                ),
        });
    const append = (text: string, agent: Option.Option<string>) =>
        Effect.asVoid(
            call(
                'session.append',
                Option.getOrElse(agent, () => 'main'),
                () => $.session.append({ message: { type: 'user', content: [{ type: 'text', text }] }, ...Option.getOrUndefined(Option.map(agent, (agentId) => ({ agentId }))) }),
                Struct.get('deny'),
            ),
        );
    const show = (group: string, shown: Record.ReadonlyRecord<string, string>) =>
        Effect.fromOption(band, () => PlatformError.badArgument({ module: 'Engine', method: 'deliver', description: `no band, group ${group}` })).pipe(
            Effect.flatMap((rows) => Ref.modify(rows, (held) => [Record.keys(Record.difference(shown, held[group] ?? {})), Record.isEmptyReadonlyRecord(shown) ? Record.remove(held, group) : Record.set(held, group, shown)] as const)),
            Effect.tap(Effect.sync(() => $.ui.invalidate('ui.render'))),
            Effect.flatMap((changed) => Effect.forEach(changed, (key) => notify(key, Record.get(shown, key)), { discard: true })),
            Semaphore.withPermit(permits),
            Effect.uninterruptible,
        );
    const isRunning = (agent: Option.Option<string>) => Effect.map(SubscriptionRef.get(turns), HashSet.has(agent));
    return Effect.as(
        Effect.addFinalizer(() =>
            Effect.forEach(Option.toArray(band), Ref.get).pipe(
                Effect.flatMap((held) => Effect.forEach(held.flatMap(Record.keys), (group) => show(group, {}), { discard: true })),
                Effect.catchCause((cause) => Effect.logWarning('band clear failed', cause)),
            ),
        ),
        {
            deliver: (notice: Notice) =>
                Notice.$match(notice, {
                    Toast: ({ text }) => Effect.sync(() => $.ui.toast(text)),
                    Notification: ({ key, text }) => notify(key, text),
                    Band: ({ group, rows }) => show(group, rows),
                    Note: ({ text, agent }) => append(text, agent),
                    Message: ({ text, agent }) =>
                        Effect.flatMap(isRunning(agent), (busy) =>
                            Match.value({ busy, agentId: Option.getOrUndefined(agent) }).pipe(
                                Match.when({ busy: true }, () => append(text, agent)),
                                Match.when({ agentId: Match.string }, ({ agentId }) => call('session.send', agentId, () => $.session.send({ to: { agentId }, text }), Struct.get('reason'))),
                                Match.orElse(() => call('prompt.submit', 'main', () => $.prompt.submit({ text }), Struct.get('drop'))),
                                Effect.asVoid,
                            ),
                        ),
                }),
            invalidate: (event: InvalidatableEventName) => Effect.sync(() => $.ui.invalidate(event)),
            compile: (bytes: Uint8Array) => call('wasm.compile', ByteSize.format(ByteSize.bytes(bytes.byteLength)), () => $.wasm.compile(bytes)),
            focus: (args: UiFocusArgs) => Effect.asVoid(call('ui.focus', args.key, () => $.ui.focus(args), Struct.get('deny'))),
            scroll: (args: UiScrollArgs) => Effect.asVoid(call('ui.scroll', args.in ?? Formatter.format(args.to), () => $.ui.scroll(args), Struct.get('deny'))),
            fetch: (url: string, init?: HttpInit) => call('http.fetch', url, () => $.http.fetch(url, init)),
            callTool: (args: AgentCallArgs) => call('agent.call', args.tool, (signal) => $.agent.call(args, { signal })),
            cwd: call('session.cwd', 'session', () => $.session.cwd()),
            root: call('session.root', 'session', () => $.session.root()),
            repo: call('session.repo', 'session', () => $.session.repo()).pipe(Effect.map(Option.fromNullOr)),
            agents: Effect.map(
                call('agent.list', 'session', () => $.agent.list()),
                (listed): Record.ReadonlyRecord<string, AgentInfo> =>
                    Record.fromIterableBy(
                        listed.values().filter((info) => !ENDED[info.status]),
                        (info) => info.id,
                    ),
            ),
            limits: call('agent.limits', 'session', () => $.agent.limits()),
            messages: (agent: Option.Option<string>) =>
                call(
                    'session.messages',
                    Option.getOrElse(agent, () => 'main'),
                    () => Option.match(agent, { onNone: () => $.session.messages(), onSome: (agentId) => $.session.messages({ agentId }) }),
                    (read) => (Array.isArray(read) ? undefined : read.deny),
                ).pipe(Effect.filterOrElse((read): read is SessionMessage[] => Array.isArray(read), Effect.die)),
            isRunning,
            turns: SubscriptionRef.changes(turns),
        },
    );
}

function makePlugin<R, F>($: EngineInterface, tools: Record.ReadonlyRecord<string, Tool<R, F>>, agents: Record.ReadonlyRecord<string, Agent>) {
    return Effect.all({
        tools: registerAll('tool.register', tools, (name, { run: _run, ...spec }) => $.tool.register({ ...spec, name }).then(({ tool }) => tool)),
        agents: registerAll('agent.register', agents, (name, { isOffered: _isOffered, ...spec }) => $.agent.register({ ...spec, name }).then(({ agent }) => agent)),
        blocked: Ref.make(HashSet.empty<readonly [string | undefined, string]>()),
    }).pipe(Effect.map((registered) => ({ ...registered, name: $.plugin.name })));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeEngine, makePlugin };
