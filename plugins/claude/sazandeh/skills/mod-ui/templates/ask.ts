import { mount } from '@rasm/claude-harness/mount';
import type { Element } from '@rasm/claude-harness/session/element';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { On } from 'claude-code';
import { Cause, Context, Duration, Effect, Layer, Option, Stream, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const WAIT = Duration.minutes(2);

// --- [TYPES] ---------------------------------------------------------------------------

class Asking extends Context.Service<Asking>()('@rasm/sazandeh/skills/mod-ui/templates/ask/Asking', { make: SubscriptionRef.make(Option.none<string>()) }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const held = (url: Option.Option<string>) => Asking.use(SubscriptionRef.set(url));

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.effect(Asking, Asking.make);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

function register(on: On) {
    mount(on, {
        layer,
        hooks: {
            'tool.call': (e, next) =>
                e.tool === 'WebFetch'
                    ? Effect.gen(function* () {
                          yield* held(Option.some(e.url));
                          const refused = yield* Ui.use((ui) =>
                              ui.ask({
                                  question: `Fetch ${e.url}?`,
                                  header: 'Fetch',
                                  options: [
                                      { label: 'Fetch', description: 'Run the call as the model wrote it' },
                                      { label: 'Skip', description: 'Refuse it, and the model reads the refusal' },
                                  ],
                              }),
                          ).pipe(
                              Effect.timeoutOption(WAIT),
                              Effect.map(
                                  Option.match({
                                      onNone: () => Option.some(`no answer in ${Duration.format(WAIT)}`),
                                      onSome: Ui.Answer.$match({
                                          Picked: ({ labels }) => (labels.includes('Fetch') ? Option.none() : Option.some('person skipped it')),
                                          Other: ({ text }) => Option.some(`person answered: ${text}`),
                                          Noted: ({ notes }) => Option.some(`person noted: ${notes}`),
                                          Declined: () => Option.some('person dismissed the question'),
                                      }),
                                  }),
                              ),
                              Effect.ensuring(held(Option.none())),
                              Effect.catch((error) => Effect.as(Effect.logWarning('ask failed', Cause.fail(error)).pipe(Effect.annotateLogs({ url: e.url })), Option.some('question not asked'))),
                          );
                          return yield* Option.match(refused, { onNone: () => next(e), onSome: (reason) => Effect.succeed({ deny: `WebFetch ${e.url}: refused, ${reason}` }) });
                      })
                    : next(e),
        },
        render: {
            state: Stream.unwrap(Asking.useSync(SubscriptionRef.changes)),
            AskUserQuestion: (_e, url, next) =>
                Option.match(url, { onNone: () => next(), onSome: (asked) => Effect.map(next(), (dialog): Element => ({ _tag: 'Box', flexDirection: 'column', children: [{ _tag: 'Text', dimColor: true, wrap: 'truncate-middle', children: `asked before the model fetches ${asked}` }, dialog] })) }),
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
