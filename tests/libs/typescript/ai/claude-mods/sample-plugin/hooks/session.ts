import { Engine } from '@rasm/claude-mods/session/engine';
import { EngineLanguageModel } from '@rasm/claude-mods/session/language-model';
import { Store } from '@rasm/claude-mods/session/store';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Ui } from '@rasm/claude-mods/session/ui';
import { Array, Cause, Config, Effect, Exit, Option, Record, Schedule, Schema, Scope, Stream, Struct, SubscriptionRef } from 'effect';
import { LanguageModel } from 'effect/ai';
import { HttpClient } from 'effect/http';
import { Label } from '#/sample-plugin/hooks/label';

// --- [TYPES] ---------------------------------------------------------------------------

type ModelOptions = Parameters<typeof EngineLanguageModel.layer>[0];

const Colors = Schema.Struct({ count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 9 })), names: Schema.Array(Schema.String.check(Schema.isMinLength(3), Schema.isMaxLength(8))).check(Schema.isMinLength(2), Schema.isMaxLength(4)), shares: Schema.Record(Schema.String, Schema.Finite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const preview = (scene: string) => Ui.use(({ theme }) => theme.preview({ backdrop: { scene } }));

const session = {
    Agents: Engine.useSync(({ agent }) => ({ call: (tool: string, input: Readonly<Record<string, unknown>>) => agent.call({ tool, input }), runAll: (...prompts: readonly string[]) => Effect.forEach(prompts, (prompt) => agent.run({ prompt, description: prompt }), { concurrency: 'unbounded' }) })),
    Engine: Effect.map(Effect.all([Engine, Ui]), ([engine, ui]) => ({
        autoMemory: engine.autoMemory,
        classify: engine.model.classify,
        isRunning: engine.turn.isRunning,
        log: ui.log,
        register: (name: string) => engine.agent.register({ name, description: 'Names a shade', prompt: 'Name a shade.' }),
        ...Struct.pick(engine.session, ['append', 'id', 'messages', 'savedMessages', 'send']),
    })),
    Label: Label.useSync((label) => ({ read: SubscriptionRef.get(label), write: Label.write })),
    LanguageModel: Effect.succeed({
        colors: (options: ModelOptions) => LanguageModel.generateObject({ prompt: 'Choose colors.', schema: Colors }).pipe(Effect.map(Struct.get('value')), Effect.provide(EngineLanguageModel.layer(options))),
        text: (options: ModelOptions) =>
            LanguageModel.generateText({ prompt: 'Choose a color.' }).pipe(
                Effect.map(({ text, usage }) => ({ text, tokens: usage.outputTokens.total })),
                Effect.provide(EngineLanguageModel.layer(options)),
            ),
        stream: (options: ModelOptions) =>
            LanguageModel.streamText({ prompt: 'Choose a color.' }).pipe(
                Stream.map((part) => (part.type === 'text-delta' ? part.delta : part.type)),
                Stream.runCollect,
                Effect.provide(EngineLanguageModel.layer(options)),
            ),
    }),
    Lease: Store.useSync((store) => ({
        take: (owner: string, isAlive: boolean) => store.lock('lease', { owner, ttl: '5 seconds', isAlive: () => Effect.succeed(isAlive) }).pipe(Effect.tap(Engine.use((engine) => engine.session.version))),
        hold: (owner: string, url: string) => store.lock('lease', { owner, ttl: '1 second' }).pipe(Effect.tap((isTaken) => (isTaken ? HttpClient.get(url) : Effect.void))),
        read: store.get('lease', Schema.Json),
        write: (value: Schema.Json) => store.set('lease', Schema.Json, value),
    })),
    ToolCalls: ToolCalls.useSync(({ records }) => ({ read: records.pipe(SubscriptionRef.get, Effect.map(Record.fromEntries)) })),
    Settings: Effect.succeed({ read: Config.all({ shade: Config.option(Config.String('SHADE')), tone: Config.option(Config.String('TONE')) }).pipe(Effect.map(Record.getSomes)) }),
    Themes: Ui.useSync(({ theme }) => ({
        set: theme.set,
        nested: preview('outer').pipe(Effect.andThen(Effect.scoped(preview('inner'))), Effect.scoped),
        crossed: Effect.gen(function* () {
            const outer = yield* Scope.make();
            const inner = yield* Scope.make();
            yield* preview('outer').pipe(Scope.provide(outer));
            yield* preview('inner').pipe(Scope.provide(inner));
            yield* Scope.close(outer, Exit.void);
            yield* Scope.close(inner, Exit.void);
        }),
        during: preview('ours').pipe(Effect.andThen(Engine.use((engine) => engine.session.version)), Effect.scoped),
    })),
    Total: Store.useSync((store) => ({
        add: (amount: number, tries: number) =>
            store.update(
                'total',
                Schema.Int,
                Option.map((total) => total + amount),
                Schedule.recurs(tries),
            ),
        count: (writers: number) => Effect.forEach(Array.range(1, writers), () => store.update('total', Schema.Int, (held) => Option.some(Option.getOrElse(held, () => 0) + 1)), { concurrency: 'unbounded', discard: true }),
        keep: store.update('total', Schema.Int, () => Option.none()),
        read: store.get('total', Schema.Int),
        set: (value: Schema.Json) => store.set('total', Schema.Json, value),
    })),
    Views: Ui.useSync(({ ask, band, draft, panes }) => ({
        ask,
        close: panes.close,
        open: panes.open,
        embolden: draft.paint(({ text }) => [{ start: 0, end: text.length, bold: true }]),
        band: (rows: Record.ReadonlyRecord<string, string>) =>
            band(
                'colors',
                Record.map(rows, (label) => ({ label, onPress: Label.write(`pressed ${label}`) })),
            ),
    })),
    Work: Engine.useSync((engine) => ({ fail: engine.session.waitUntil('sync', new Cause.UnknownError('upstream', 'colors unread')) })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { session };
