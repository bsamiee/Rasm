import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Effect, Queue, Schema, Stream, Struct } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Router, Subscription, UiAtom, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Localized } from '#/localized';

// --- [TYPES] ---------------------------------------------------------------------------

const Status = Schema.Literals(['saved', 'edited', 'saving', 'failed']);

const Request = Schema.Literals(['save', 'discard']);

const Answer = Schema.Literals([...Request.literals, 'stay']);

interface Draft {
    readonly id: string;
    readonly title?: string | undefined;
    readonly status: typeof Status.Type;
    readonly request: (request: typeof Request.Type) => void;
}

const Message = UiSchema.TaggedEnum({ Blocked: { attempt: Router.Attempt }, Answered: { answer: Answer }, ChangedStatuses: { statuses: Schema.Array(Status) } });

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
        const answer = yield* Question.ask<typeof Answer.Type>({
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
            registry
                .get(drafts)
                .filter(({ status }) => status !== 'saved')
                .forEach((draft) => (answer === 'stay' ? undefined : draft.request(answer)));
        });
        return Message.Answered({ answer });
    }).pipe(Effect.catchCause((cause) => Effect.as(Effect.logError('unsaved changes question failed', cause), Message.Answered({ answer: 'stay' }))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const UnsavedChangesGuard = Object.assign(
    Html.component({ name: 'UnsavedChangesGuard', model: Model, message: Message, reads: { drafts: Drafts, ...Localized.reads } }).make({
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
        Request,
        register: ({ status = 'saved', ...draft }: Pick<Draft, 'id' | 'title'> & { readonly status?: typeof Status.Type }) =>
            Stream.callback<typeof Request.Type, never, AtomRegistry.AtomRegistry>((queue) =>
                Effect.flatMap(AtomRegistry.AtomRegistry, (registry) =>
                    Effect.acquireRelease(
                        Effect.sync(() => registry.set(drafts, Array.append({ ...draft, status, request: (request: typeof Request.Type) => Queue.offerUnsafe(queue, request) }))),
                        () => Effect.sync(() => registry.set(drafts, (current) => current.filter(({ id }) => id !== draft.id))),
                    ),
                ),
            ),
        setStatus: (id: string, status: typeof Status.Type) => Drafts.set((current) => current.map((draft) => (draft.id === id ? { ...draft, status } : draft))),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnsavedChangesGuard };
