import { recordToolCalls } from '@rasm/claude-mods/hooks/record-tool-calls';
import { runHook } from '@rasm/claude-mods/hooks/run';
import { hookTurnStep } from '@rasm/claude-mods/hooks/turn-step';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { CurrentToolCall } from '@rasm/claude-mods/session/current-tool-call';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Engine } from '@rasm/claude-mods/session/engine';
import { ToolCalls } from '@rasm/claude-mods/session/tool-calls';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PluginOptions } from 'claude-code';
import { Cause, Channel, Config, Effect, Layer, Option, Schema, Stream, SubscriptionRef } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { Label } from '#/sample-plugin/hooks/label';
import { runOperation } from '#/sample-plugin/hooks/run-operation';
import { session } from '#/sample-plugin/hooks/session';
import { swatches } from '#/sample-plugin/hooks/swatches';
import { system } from '#/sample-plugin/hooks/system';

// --- [OPERATIONS] ----------------------------------------------------------------------

const broken = (part: string) => new Cause.UnknownError('upstream', `${part} broke`);
const perform = runOperation<Label | ToolCalls>({ ...session, ...system, Engine, Ui });

// --- [COMPOSITION] ---------------------------------------------------------------------

const doubles = Toolkit.make(
    Tool.make('double', { description: 'Doubles a count', parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Struct({ doubled: Schema.Int }), failure: Schema.String, dependencies: [CurrentToolCall] })
        .annotate(Tool.Title, 'Double')
        .annotate(Tool.Readonly, true),
);

const lifetime = Layer.effectDiscard(Effect.acquireRelease(Effect.flatMap(Effect.option(Config.String('SAMPLE_REFUSAL')), Option.match({ onNone: () => Effect.logInfo('layer opened'), onSome: broken })), () => Effect.logInfo('layer closed')));

const tools = doubles.toLayer({
    double: ({ count }) =>
        count > 100
            ? Effect.fail(`${count} is over 100`)
            : Effect.as(
                  CurrentToolCall.use(({ extend }) => extend({ context: ['doubled once'] })),
                  { doubled: count * 2 },
              ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on: On, options: PluginOptions) => {
    const mod = new Mod({
        toolkit: Toolkit.merge(doubles, swatches.toolkit),
        layer: Layer.mergeAll(Label.layer, ToolCalls.layer, lifetime, tools, swatches.layer),
        commands: { evaluate: { description: 'Runs one operation', aliases: ['compute'], run: (e) => perform(e.args) } },
        agents: { colors: { description: 'Names colors', prompt: 'Name a color.', tools: ['Read', 'double'], isOffered: false } },
        render: {
            state: Stream.unwrap(Label.useSync(SubscriptionRef.changes)),
            Placed: (_, state) => Effect.succeed(ModElement.Text({ children: state })),
            Pane: {
                broken: { title: 'Broken', draw: () => broken('drawing') },
                inspector: {
                    title: 'Inspector',
                    beforeClose: Label.use((label) =>
                        label.pipe(
                            SubscriptionRef.get,
                            Effect.map((text) => text !== 'unsaved'),
                        ),
                    ),
                    draw: (_, state) =>
                        Effect.succeed(
                            ModElement.Box({
                                children: [
                                    ModElement.Text({ children: state }),
                                    ModElement.Button({ key: 'mark', label: 'Mark', onPress: () => Label.write('marked') }),
                                    ModElement.Button({ key: 'break', label: 'Break', onPress: () => broken('handler') }),
                                    ModElement.Input({ key: 'name', value: state, onSubmit: (value) => Label.write(value) }),
                                    ModElement.Raster(Ui.raster({ key: 'swatch', columns: 1, rows: 1 }, () => ({ glyph: 'X' }))),
                                ],
                            }),
                        ),
                },
            },
        },
    });
    registerMod(on, options, mod);
    recordToolCalls(on, mod);
    on('prompt.submit', { origin: { kind: 'composer' } }, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.gen(function* () {
                yield* e.text === 'break first' ? broken('hook') : Effect.void;
                const answer = yield* proceed({ ...e, text: e.text.toUpperCase() });
                yield* e.text === 'break last' ? broken('hook') : Effect.void;
                return answer;
            }),
        ),
    );
    on('classic.Stop', {}, ($, e, next) =>
        runHook($, mod, next, (proceed) =>
            Effect.flatMap(
                Engine.use((engine) => engine.session.claimStop(e, 'review pending')),
                (isClaimed) => (isClaimed ? Effect.succeed({ block: 'review pending' }) : proceed(e)),
            ),
        ),
    );
    hookTurnStep(on, { agentId: 'writer' }, mod, (_, { reply }) => Effect.succeedSome(reply({ answer: 'Cerulean', toolUses: [{ name: 'Read', input: { file_path: '/colors' } }] })));
    hookTurnStep(on, { agentId: 'judge' }, mod, (_, next) =>
        Effect.gen(function* () {
            const { remainingMs } = next.budget;
            yield* Effect.sleep('50 millis');
            return Option.some(next.reply({ answer: [`asked by ${next.origin.plugin}`, next.signal.aborted ? 'aborted' : 'wanted', next.budget.remainingMs < remainingMs ? 'in less time' : 'in the same time'].join(', ') }));
        }),
    );
    hookTurnStep(on, { agentId: 'passer' }, mod, () => Effect.succeedNone);
    hookTurnStep(on, { agentId: 'thinker' }, mod, (e, { proceed }) =>
        Effect.never.pipe(
            Effect.onInterrupt(() => Effect.logInfo('thinking stopped')),
            Effect.as(Option.some(proceed(e))),
        ),
    );
    hookTurnStep(on, { agentId: 'caller' }, mod, (e, { proceed }) => Effect.succeedSome(proceed(e).pipe(Channel.map((chunk) => (chunk.kind === 'text' ? { ...chunk, text: chunk.text.toUpperCase() } : chunk)))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
