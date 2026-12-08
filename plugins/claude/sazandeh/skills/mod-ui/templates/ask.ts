import type { Element } from '@rasm/claude-harness/host/element';
import { mount } from '@rasm/claude-harness/mount';
import { Ui } from '@rasm/claude-harness/session/ui';
import type { On } from 'claude-code';
import { Context, Duration, Effect, Layer, Option, Stream, SubscriptionRef } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WAIT = Duration.minutes(2);

// --- [SERVICES] ------------------------------------------------------------------------

class Asking extends Context.Service<Asking, { readonly url: SubscriptionRef.SubscriptionRef<Option.Option<string>> }>()('@rasm/sazandeh/skills/mod-ui/templates/ask/Asking') {
    static readonly layer = Option.none<string>().pipe(SubscriptionRef.make, Effect.bindTo('url'), Layer.effect(Asking));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const held = (url: Option.Option<string>) => Asking.use((asking) => SubscriptionRef.set(asking.url, url));

// --- [COMPOSITION] ---------------------------------------------------------------------

function register(on: On) {
    mount(on, {
        layer: Asking.layer,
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
                              Effect.catch((error) => Effect.as(Effect.logWarning('ask failed', error).pipe(Effect.annotateLogs({ url: e.url })), Option.some('question not asked'))),
                          );
                          return yield* Option.match(refused, { onNone: () => next(e), onSome: (reason) => Effect.succeed({ deny: `WebFetch ${e.url}: refused, ${reason}` }) });
                      })
                    : next(e),
        },
        render: {
            state: Stream.unwrap(Asking.use((asking) => Effect.succeed(asking.url.pipe(SubscriptionRef.changes)))),
            AskUserQuestion: (_e, url, next) =>
                Option.match(url, {
                    onNone: () => next(),
                    onSome: (asked) => Effect.map(next(), (dialog): Element => ({ _tag: 'Box', flexDirection: 'column', children: [{ _tag: 'Text', dimColor: true, wrap: 'truncate-middle', children: `asked before the model fetches ${asked}` }, dialog] })),
                }),
        },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
