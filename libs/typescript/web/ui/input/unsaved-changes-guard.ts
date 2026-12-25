import { Format } from '@rasm/intl/format';
import { LocaleKey } from '@rasm/intl/locale-key';
import { translate } from '@rasm/intl/translate';
import { Array, Effect, Queue, Schema, Stream, Struct } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Router, Subscription, UiAtom, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Status = Schema.Literals(['saved', 'edited', 'saving', 'failed']);

type Request = 'save' | 'discard';

interface Draft {
    readonly id: string;
    readonly title?: string | undefined;
    readonly status: typeof Status.Type;
    readonly request: (request: Request) => void;
}

const Message = UiSchema.TaggedEnum({ Blocked: { attempt: Router.Attempt }, Answered: { answer: Schema.Literals(['save', 'discard', 'stay']) }, ChangedStatuses: { statuses: Schema.Array(Status) } });

const Model = Schema.Struct({ language: Schema.String, attempt: Schema.NullOr(Router.Attempt), phase: Schema.Literals(['idle', 'asking', 'waiting', 'saving']), hasUnsavedChanges: Schema.Boolean });

// --- [VALUES] --------------------------------------------------------------------------

const text = translate(
    'en',
    { title: 'Leave without saving?', save: 'Save and leave', discard: 'Leave without saving', stay: 'Stay' },
    { ar: { title: 'المغادرة دون حفظ؟', save: 'حفظ ومغادرة', discard: 'مغادرة دون حفظ', stay: 'البقاء' }, fa: { title: 'بدون ذخیره می‌روید؟', save: 'ذخیره و خروج', discard: 'خروج بدون ذخیره', stay: 'ماندن' } },
);

const idle = { attempt: null, phase: 'idle' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const drafts: Atom.Writable<readonly Draft[], (current: readonly Draft[]) => readonly Draft[]> = Atom.writable(
    (): readonly Draft[] => [],
    (context, change: (current: readonly Draft[]) => readonly Draft[]) => context.setSelf(change(context.get(drafts))),
).pipe(Atom.keepAlive);

const Drafts = UiAtom.share(drafts, { name: 'UnsavedDrafts' });

const isUnsent = ({ status }: Draft) => status === 'edited' || status === 'failed';

const askToLeave = (locale: Intl.Locale) => {
    const labels = text(locale);
    return Effect.gen(function* () {
        const registry = yield* AtomRegistry.AtomRegistry;
        const { Question } = yield* Effect.promise(() => import('#/overlays/question'));
        const titles = registry
            .get(drafts)
            .filter(isUnsent)
            .flatMap(({ title }) => Array.fromNullishOr(title));
        const answer = yield* Question.ask<'save' | 'discard' | 'stay'>({
            title: labels.title,
            description: Array.match(titles, { onEmpty: () => undefined, onNonEmpty: (named) => Format.of(locale).list(named) }),
            answers: [
                { label: labels.save, value: 'save' },
                { label: labels.discard, value: 'discard', tone: 'danger' },
                { label: labels.stay, value: 'stay' },
            ],
            dismissValue: 'stay',
        });
        yield* Effect.sync(() => {
            const unsavedDrafts = answer === 'stay' ? [] : registry.get(drafts).filter(({ status }) => status !== 'saved');
            unsavedDrafts.forEach((draft) => draft.request(answer === 'save' ? 'save' : 'discard'));
        });
        return Message.Answered({ answer });
    }).pipe(Effect.catchCause((cause) => Effect.as(Effect.logError('unsaved changes question failed', cause), Message.Answered({ answer: 'stay' }))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnsavedChangesGuard = Object.assign(
    Html.component({ name: 'UnsavedChangesGuard', model: Model, message: Message, reads: { drafts: Drafts, locale: { provider: LocaleKey, optional: true } } }).make({
        init: () => ({ ...idle, language: 'en', hasUnsavedChanges: false }),
        update: {
            Blocked: ($, { attempt }) => $.evolve({ language: $.reads.locale?.baseName ?? $.model.language, attempt, phase: $.reads.drafts.some(isUnsent) ? ('asking' as const) : ('waiting' as const) }),
            Answered: ($, { answer }) => (answer === 'stay' ? $.evolve(idle) : $.evolve({ phase: 'saving' as const })),
            ChangedStatuses: ($, { statuses }) => {
                const { attempt, phase } = $.model;
                const hasUnsavedChanges = Array.isReadonlyArrayNonEmpty(statuses);
                const isLeaving = phase === 'waiting' || phase === 'saving';
                const hasFailed = isLeaving && statuses.includes('failed');
                const next = phase === 'waiting' && statuses.includes('edited') ? ('asking' as const) : phase;
                return attempt !== null && isLeaving && !hasUnsavedChanges ? $.evolve({ ...idle, hasUnsavedChanges }).run(Router.Retry.make({ attempt }).pipe(Command.asNoop)) : $.evolve(hasFailed ? { ...idle, hasUnsavedChanges } : { phase: next, hasUnsavedChanges });
            },
        },
        subscriptions: ({ model }) => [
            Subscription.make('statuses', Stream.unwrap(Effect.map(AtomRegistry.AtomRegistry, (registry) => AtomRegistry.toStream(registry, drafts).pipe(Stream.map((current) => Message.ChangedStatuses({ statuses: current.map(Struct.get('status')).filter((status) => status !== 'saved') })))))),
            model.hasUnsavedChanges && Router.blocked('unsaved-changes', (attempt) => Message.Blocked({ attempt })),
            model.phase === 'asking' && Subscription.make('question', [model.language], () => Stream.fromEffect(askToLeave(new Intl.Locale(model.language)))),
        ],
        view: (h) => h.span.attr('hidden', ''),
    }),
    {
        Status,
        register: ({ id, title, status = 'saved' }: { readonly id: string; readonly title?: string | undefined; readonly status?: typeof Status.Type }): Stream.Stream<Request, never, AtomRegistry.AtomRegistry> =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const registry = yield* AtomRegistry.AtomRegistry;
                    const requests = yield* Queue.unbounded<Request>();
                    const draft: Draft = {
                        id,
                        title,
                        status,
                        request: (request) => {
                            Queue.offerUnsafe(requests, request);
                        },
                    };
                    yield* Effect.acquireRelease(
                        Effect.sync(() => registry.set(drafts, Array.append(draft))),
                        () =>
                            Effect.sync(() =>
                                registry.set(
                                    drafts,
                                    Array.filter((current) => current.id !== id),
                                ),
                            ),
                    );
                    return Stream.fromQueue(requests);
                }),
            ),
        setStatus: (id: string, status: typeof Status.Type) => Drafts.set((current) => current.map((draft) => (draft.id === id ? { ...draft, status } : draft))),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnsavedChangesGuard };
