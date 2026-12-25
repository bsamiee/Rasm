import { runHook } from '@rasm/claude-mods/hooks/run';
import { Mod } from '@rasm/claude-mods/mod';
import { registerMod } from '@rasm/claude-mods/register';
import { Answer } from '@rasm/claude-mods/session/answer';
import { ModElement } from '@rasm/claude-mods/session/element';
import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PluginOptions } from 'claude-code';
import { Array, Context, Duration, Effect, HashSet, Layer, Option, Record, Schema, Stream, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const WAIT = Duration.minutes(2);

// --- [TYPES] ---------------------------------------------------------------------------

class FetchQuestions extends Context.Service<FetchQuestions>()('@rasm/sazandeh/skills/mod-ui/templates/ask/FetchQuestions', { make: SubscriptionRef.make({ prompts: Record.empty<string, string>(), allowedHosts: HashSet.empty<string>() }) }) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeQuestion = Schema.decodeUnknownOption(Schema.Struct({ question: Schema.String }));

const refusal = Effect.fnUntraced(function* ({ url, prompt }: { readonly url: string; readonly prompt: string }) {
    const [ui, questions] = yield* Effect.all([Ui, FetchQuestions]);
    const host = URL.canParse(url) ? new URL(url).host : url;
    const question = `Fetch ${url}?`;
    const { allowedHosts } = yield* SubscriptionRef.getAndUpdate(questions, (state) => ({ ...state, prompts: Record.set(state.prompts, question, prompt) }));
    const answer = ui.ask({
        question,
        header: 'Fetch',
        options: [
            { label: 'Once', description: 'Run the call as the model wrote it' },
            { label: 'Host', description: `Run every fetch of ${host} until Claude Code exits` },
            { label: 'Skip', description: 'Refuse it, and the model reads the refusal' },
        ],
    });
    return yield* HashSet.has(allowedHosts, host)
        ? Effect.succeedNone
        : Effect.flatMap(
              Effect.timeoutOption(answer, WAIT),
              Option.match({
                  onNone: () => Effect.succeedSome(`no answer in ${Duration.format(WAIT)}`),
                  onSome: Answer.$match({
                      Picked: ({ labels: [label] }) => Effect.as(label === 'Host' ? SubscriptionRef.update(questions, (state) => ({ ...state, allowedHosts: HashSet.add(state.allowedHosts, host) })) : Effect.void, label === 'Skip' ? Option.some('person skipped it') : Option.none()),
                      Other: ({ text }) => Effect.succeedSome(`person answered: ${text}`),
                      Noted: ({ notes }) => Effect.succeedSome(`person noted: ${notes}`),
                      Declined: () => Effect.succeedSome('person dismissed the question'),
                  }),
              }),
          ).pipe(Effect.catchReason('ModError', 'Denied', () => Effect.succeedSome('nobody could be asked in this session')));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const mod = new Mod({
    layer: FetchQuestions.layer,
    render: {
        state: Stream.unwrap(FetchQuestions.useSync(SubscriptionRef.changes)),
        AskUserQuestion: (e, { prompts }, next) =>
            Option.match(
                Array.findFirst(e.props.questions, (input) => Option.flatMap(decodeQuestion(input), ({ question }) => Record.get(prompts, question))),
                { onNone: () => next(), onSome: (prompt) => Effect.map(next(), (dialog) => ModElement.Box({ flexDirection: 'column', children: [ModElement.Text({ dimColor: true, maxLines: 3, children: `the model wants to read: ${prompt}` }), dialog] })) },
            ),
    },
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on: On, options: PluginOptions) => {
    registerMod(on, options, mod);
    on('tool.call', { tool: 'WebFetch' }, ($, e, next) =>
        runHook(
            $,
            mod,
            next,
            Effect.fnUntraced(function* (proceed) {
                return yield* Option.match(yield* refusal(e), { onNone: () => proceed(e), onSome: (reason) => Effect.succeed({ deny: `WebFetch ${e.url}: refused, ${reason}` }) });
            }),
        ),
    ).catch((_, e, proceed) => (proceed.called ? proceed(e) : { deny: `WebFetch ${e.url}: refused, question not asked` }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
