import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Ui } from '@rasm/claude-mods/session/ui';
import { Array, Cause, Config, Effect, Exit, HashMap, Option, Record, Schedule, Schema, Scope, Stream, SubscriptionRef } from 'effect';
import { HttpClient } from 'effect/http';
import { Label } from '#/sample-plugin/hooks/label';
import { languageModel } from '#/sample-plugin/hooks/language-model';

// --- [VALUES] --------------------------------------------------------------------------

const version = Engine.use((engine) => engine.session.version());

// --- [OPERATIONS] ----------------------------------------------------------------------

const preview = (scene: string) => Ui.use(({ theme }) => theme.preview({ backdrop: { scene } }));

const session = {
    Agents: Engine.useSync(({ agent }) => ({ runAll: (...prompts: readonly string[]) => Effect.forEach(prompts, (prompt) => agent.run({ prompt, description: prompt }), { concurrency: 'unbounded' }) })),
    Label: Label.useSync((label) => ({ read: SubscriptionRef.get(label), write: Label.write })),
    LanguageModel: Effect.succeed(languageModel),
    Lease: Store.useSync((store) => ({
        hold: (owner: string, url: string) => store.lock('lease', { owner, ttl: '1 second' }).pipe(Effect.tap((isTaken) => (isTaken ? HttpClient.get(url) : Effect.void))),
        read: store.get('lease', Schema.Json),
        take: (owner: string, isAlive: boolean) => store.lock('lease', { owner, ttl: '5 seconds', isAlive: () => Effect.succeed(isAlive) }).pipe(Effect.tap(version)),
        write: (value: Schema.Json) => store.set('lease', Schema.Json, value),
    })),
    Rows: Ui.useSync(({ placedRows }) => ({ read: Effect.flatMap(Stream.runHead(placedRows), Effect.fromOption) })),
    Settings: Effect.succeed({ read: Config.all({ shade: Config.option(Config.String('SHADE')), tone: Config.option(Config.String('TONE')) }).pipe(Effect.map(Record.getSomes)) }),
    Themes: Effect.succeed({
        crossed: Effect.gen(function* () {
            const [outer, inner] = yield* Effect.all([Scope.make(), Scope.make()]);
            yield* preview('outer').pipe(Scope.provide(outer));
            yield* preview('inner').pipe(Scope.provide(inner));
            yield* Scope.close(outer, Exit.void);
            yield* Scope.close(inner, Exit.void);
        }),
        during: preview('ours').pipe(Effect.andThen(version), Effect.scoped),
        nested: preview('outer').pipe(Effect.andThen(Effect.scoped(preview('inner'))), Effect.scoped),
    }),
    ToolCalls: ToolCalls.useSync(({ records }) => ({ read: records.pipe(SubscriptionRef.get, Effect.map(HashMap.toValues)) })),
    Total: Store.useSync((store) => ({
        add: (amount: number, tries: number) =>
            store.update(
                'total',
                Schema.Int,
                Option.map((total) => total + amount),
                Schedule.recurs(tries),
            ),
        count: (writers: number) => Effect.forEach(Array.range(1, writers), () => store.update('total', Schema.Int, (total) => Option.some(Option.getOrElse(total, () => 0) + 1)), { concurrency: 'unbounded', discard: true }),
        keep: store.update('total', Schema.Int, () => Option.none()),
        read: store.get('total', Schema.Int),
        set: (value: Schema.Json) => store.set('total', Schema.Json, value),
    })),
    Views: Ui.useSync(({ band, paintDraft }) => ({
        band: (rows: Record.ReadonlyRecord<string, string>) =>
            band(
                'colors',
                Record.map(rows, (label) => ({ label, onPress: Label.write(`pressed ${label}`) })),
            ),
        embolden: paintDraft(({ text }) => [{ start: 0, end: text.length, bold: true }]),
    })),
    Work: Engine.useSync((engine) => ({ fail: engine.session.waitUntil(new Cause.UnknownError('upstream', 'colors unread'), { label: 'sync' }) })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { session };
