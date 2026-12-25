import { translate } from '@rasm/intl/translate';
import { Array, Effect, Predicate, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Command, Component, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, PopoverDismissReason, type PopoverProps } from 'effect/ui/kit';
import type { ActionButton } from '#/actions/button';
import { decorate } from '#/decorate';
import { HeadingLevel } from '#/heading-level';
import { LocaleProvider, type Localized } from '#/localization';
import { Overlay } from '#/overlay';
import { OverlayDialog } from '#/overlays/dialog';
import { OverlayPopover } from '#/overlays/popover';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { pending: 'Wait until this is done', failed: 'That did not work' }, { ar: { pending: 'انتظر حتى ينتهي هذا', failed: 'لم ينجح ذلك' }, fa: { pending: 'تا پایان کار صبر کنید', failed: 'انجام نشد' } });

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pressed: { index: Schema.Int }, Answered: { value: Schema.Any }, Failed: { error: Schema.NullOr(Schema.String) }, Dismissed: { reason: PopoverDismissReason }, Settled: { open: Schema.Boolean } });

interface Question<Answer, Leave = { readonly value?: never; readonly effect?: never }> {
    readonly title: string;
    readonly description?: string | undefined;
    readonly anchor?: PopoverProps['anchor'];
    readonly answers: readonly (Pick<ActionButton<never>, 'label' | 'description' | 'tone' | 'disabled'> & ({ readonly value: Answer; readonly effect?: never } | { readonly effect: Effect.Effect<Answer, string>; readonly value?: never } | Leave))[];
    readonly form?: ((h: Localized<typeof Message.Type>, answer: (value: Answer) => typeof Message.Type) => View.Input<typeof Message.Type>) | undefined;
    readonly dismissValue?: Answer | undefined;
}

const QuestionSchema = Schema.declare((value: unknown): value is Question<unknown> => Predicate.hasProperty(value, 'answers'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const RunAnswer = Command.make('QuestionAnswer', { args: { effect: Schema.Any } }, ({ effect }: { readonly effect: Effect.Effect<unknown, string> }) =>
    effect.pipe(
        Effect.match({ onSuccess: (value) => Message.Answered({ value }), onFailure: (error) => Message.Failed({ error }) }),
        Effect.catchDefect((defect) => Effect.as(Effect.logError(defect), Message.Failed({ error: null }))),
    ),
);

const QuestionView = Html.component({
    name: 'Question',
    props: Schema.Struct({ question: QuestionSchema, open: Schema.optional(Schema.Boolean) }),
    model: Schema.Struct({ pendingIndex: Schema.NullOr(Schema.Int), error: Schema.NullOr(Schema.String) }),
    message: Message,
    events: Schema.Union([Message.cases.Answered, Message.cases.Dismissed, Message.cases.Settled]),
    reads: { locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: () => ({ pendingIndex: null, error: null }),
    update: {
        Pressed: ($, { index }) => {
            const answer = Array.getUnsafe($.props.question.answers, index);
            return answer.effect === undefined ? $.emit('value' in answer ? Message.Answered({ value: answer.value }) : Message.Dismissed({ reason: 'close-press' })) : $.set({ pendingIndex: index, error: null }).run(RunAnswer.make({ effect: answer.effect }));
        },
        Answered: ($, event) => $.set({ pendingIndex: null, error: null }).emit(event),
        Failed: ($, { error }) => ({ pendingIndex: null, error: error ?? texts($.reads.locale).failed }),
        Dismissed: ($, event) => $.emit(event),
        Settled: ($, event) => $.emit(event),
    },
    view: (h, { pendingIndex, error }) => {
        const { question, open } = h.props;
        const { title, description, anchor, answers, form } = question;
        const isPending = pendingIndex !== null;
        const safeIndex = answers.findIndex(({ tone, disabled = false }) => tone !== 'danger' && disabled === false);
        const body = h.div.children(
            form?.(h, (value) => Message.Answered({ value })),
            decorate(h.p, 'error').attr('role', 'alert').children(error),
        );
        const buttons = answers.map(({ label, description: details, tone, disabled = false }, index) =>
            Button(h, {
                element: decorate(h.button.key(`${index}`), 'button', { tone, variant: index === safeIndex ? 'outline' : 'solid' }).attrs({
                    autofocus: open === true && form === undefined && index === safeIndex ? '' : undefined,
                    'aria-busy': index === pendingIndex ? 'true' : undefined,
                    'aria-description': Predicate.isString(disabled) ? disabled : details,
                }),
                props: { disabled: disabled !== false || isPending, focusableWhenDisabled: isPending || Predicate.isString(disabled) },
                onPress: Message.Pressed({ index }),
            }).children(label),
        );
        const footer = h.footer.class('part-overlay-footer').children(buttons);
        const titleId = h.id('title');
        const drawSection = () =>
            HeadingLevel(h, { view: ({ heading }) => h.section.attrs({ class: 'part-Question', 'aria-labelledby': titleId }).children(decorate(heading, 'title').attr('id', titleId).children(title), description === undefined ? undefined : decorate(h.p, 'description').children(description), body, footer) });
        const drawOverlay = (isOpen: boolean) => {
            const options = { title, description, open: isOpen, blockedReason: isPending ? texts(h.reads.locale).pending : undefined, onOpen: (_open: boolean, reason: PopoverDismissReason) => Message.Dismissed({ reason }), onSettled: (hasOpened: boolean) => Message.Settled({ open: hasOpened }) };
            return anchor === undefined ? OverlayDialog(h, { ...options, alert: answers.some(({ tone }) => tone === 'danger'), children: () => body, footer: () => buttons }) : OverlayPopover(h, { ...options, anchor, modal: true, initialFocus: true, children: () => [body, footer] });
        };
        return open === undefined ? drawSection() : drawOverlay(open);
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ask = <Answer>({ dismissValue, ...question }: Question<Answer>) =>
    Overlay.open<Answer>((h, { open, answer, onOpen, onSettled }) => QuestionView(h, { props: { open, question }, onEmit: { Answered: ({ value }: { readonly value: Answer }) => answer(value), Dismissed: ({ reason }) => onOpen(false, reason), Settled: (event) => onSettled(event.open) } }), {
        dismiss: dismissValue === undefined ? undefined : () => Effect.succeedSome(dismissValue),
    });

class AskQuestion extends Command.Service<AskQuestion>()('@rasm/web-ui/overlays/question/AskQuestion', { args: { question: QuestionSchema }, success: Schema.Any }) {
    static readonly layer = this.toLayer(
        Effect.map(
            AtomRegistry.AtomRegistry,
            (registry) =>
                ({ question }) =>
                    ask(question).pipe(Effect.orDie, Effect.provideService(AtomRegistry.AtomRegistry, registry)),
        ),
    );
}

const command = <Msg>({ dismissValue, ...question }: Question<Msg>) => AskQuestion.make({ question: { ...question, dismissValue: dismissValue ?? Component.noop } }).pipe(Command.map((message: Msg) => message));

const drawQuestion = <Answer, Msg>(h: Html.H<Msg>, { key, onAnswer, ...question }: Omit<Question<Answer, never>, 'anchor' | 'dismissValue'> & { readonly key?: string | undefined; readonly onAnswer: (value: Answer) => Msg }) =>
    QuestionView(h, { key, props: { question }, onEmit: { Answered: ({ value }: { readonly value: Answer }) => onAnswer(value), Dismissed: () => undefined, Settled: () => undefined } });

const Question = Object.assign(drawQuestion, { ask, command, layer: AskQuestion.layer });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Question };
