import { translate } from '@rasm/intl/translate';
import { Array, Effect, Option, Predicate, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Command, Component, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, PopoverDismissReason, type PopoverProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import type { UiError } from '#/errors';
import { HeadingLevel } from '#/heading-level';
import { LocaleProvider, type Localized } from '#/localization';
import { Overlay } from '#/overlay';
import { OverlayDialog } from '#/overlays/dialog';
import { OverlayPopover } from '#/overlays/popover';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { pending: 'Wait until this is done', failed: 'That did not work' }, { ar: { pending: 'انتظر حتى ينتهي هذا', failed: 'لم ينجح ذلك' }, fa: { pending: 'تا پایان کار صبر کنید', failed: 'انجام نشد' } });

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pressed: { index: Schema.Int }, Submitted: { effect: Schema.Any }, Completed: {}, Failed: { error: Schema.NullOr(Schema.String) }, Dismissed: { reason: PopoverDismissReason }, Settled: { open: Schema.Boolean } });

interface AnswerOption {
    readonly label: string;
    readonly description?: string | undefined;
    readonly tone?: StyleOptions['tone'];
    readonly disabled?: boolean | string | undefined;
}

interface QuestionText {
    readonly title: string;
    readonly description?: string | undefined;
}

interface OverlayText extends QuestionText {
    readonly anchor?: PopoverProps['anchor'];
}

interface AskedQuestion<Answer> extends OverlayText {
    readonly answers: readonly (AnswerOption & ({ readonly value: Answer } | { readonly effect: Effect.Effect<Answer, string> }))[];
    readonly form?: ((h: Localized<typeof Message.Type>, answer: (value: Answer) => typeof Message.Type) => View.Input<typeof Message.Type>) | undefined;
    readonly dismissValue?: Answer | undefined;
}

interface QuestionContent extends OverlayText {
    readonly answers: readonly (AnswerOption & { readonly effect?: Effect.Effect<void, string> | undefined })[];
    readonly drawForm?: ((h: Localized<typeof Message.Type>) => View.Input<typeof Message.Type>) | undefined;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const RunAnswer = Command.make('QuestionAnswer', { args: { effect: Schema.Any } }, ({ effect }: { readonly effect: Effect.Effect<void, string> }) =>
    effect.pipe(
        Effect.match({ onSuccess: () => Message.Completed(), onFailure: (error) => Message.Failed({ error }) }),
        Effect.catchDefect((defect) => Effect.as(Effect.logError(defect), Message.Failed({ error: null }))),
    ),
);

const QuestionView = Html.component({
    name: 'Question',
    props: Schema.Struct({ content: Schema.declare((value: unknown): value is QuestionContent => Predicate.hasProperty(value, 'answers')), open: Schema.optional(Schema.Boolean) }),
    model: Schema.Struct({ pendingIndex: Schema.NullOr(Schema.Int), error: Schema.NullOr(Schema.String) }),
    message: Message,
    events: Schema.Union([Message.cases.Pressed, Message.cases.Dismissed, Message.cases.Settled]),
    reads: { locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: () => ({ pendingIndex: null, error: null }),
    update: {
        Pressed: ($, event) => {
            const effect = $.props.content.answers[event.index]?.effect;
            return effect === undefined ? $.set($.model).emit(event) : $.set({ pendingIndex: event.index, error: null }).run(RunAnswer.make({ effect }));
        },
        Submitted: ($, args) => $.set({ pendingIndex: null, error: null }).run(RunAnswer.make(args)),
        Completed: () => ({ pendingIndex: null, error: null }),
        Failed: ($, { error }) => ({ pendingIndex: null, error: error ?? texts($.reads.locale).failed }),
        Dismissed: ($, event) => $.set($.model).emit(event),
        Settled: ($, event) => $.set($.model).emit(event),
    },
    view: (h, { pendingIndex, error }) => {
        const { content, open } = h.props;
        const { title, description, anchor, answers, drawForm } = content;
        const isPending = pendingIndex !== null;
        const safeIndex = Array.findFirstIndex(answers, ({ tone, disabled = false }) => tone !== 'danger' && disabled === false).pipe(Option.getOrElse(() => -1));
        const body = h.div.children(drawForm?.(h), decorate(h.p, 'error').attr('role', 'alert').children(error));
        const buttons = answers.map(({ label, description: details, tone, disabled = false }, index) =>
            Button(h, {
                element: decorate(h.button.key(`${index}`), 'button', { tone, variant: index === safeIndex ? 'outline' : 'solid' }).attrs({
                    autofocus: open === true && drawForm === undefined && index === safeIndex ? '' : undefined,
                    'aria-busy': index === pendingIndex ? 'true' : undefined,
                    'aria-description': Predicate.isString(disabled) ? disabled : details,
                }),
                props: { disabled: disabled !== false || isPending, focusableWhenDisabled: isPending || Predicate.isString(disabled) },
                onPress: Message.Pressed({ index }),
            }).children(label),
        );
        const footer = h.footer.attr('part', 'overlay-footer').children(buttons);
        const titleId = h.id('title');
        const drawSection = () =>
            HeadingLevel(h, { view: ({ heading }) => h.section.attrs({ part: 'Question', 'aria-labelledby': titleId }).children(decorate(heading, 'title').attr('id', titleId).children(title), description === undefined ? undefined : decorate(h.p, 'description').children(description), body, footer) });
        const drawOverlay = (isOpen: boolean) => {
            const options = {
                title,
                description,
                open: isOpen,
                blocked: isPending ? texts(h.reads.locale).pending : undefined,
                onOpen: (_open: boolean, reason: PopoverDismissReason) => Message.Dismissed({ reason }),
                onSettled: (hasOpened: boolean) => Message.Settled({ open: hasOpened }),
            };
            return anchor === undefined ? OverlayDialog(h, { ...options, alert: answers.some(({ tone }) => tone === 'danger'), children: () => body, footer: () => buttons }) : OverlayPopover(h, { ...options, anchor, modal: true, initialFocus: true, children: () => [body, footer] });
        };
        return open === undefined ? drawSection() : drawOverlay(open);
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ask = <Answer>({ answers, form, dismissValue, ...text }: AskedQuestion<Answer>): Effect.Effect<Answer, UiError, AtomRegistry.AtomRegistry> =>
    Overlay.open<Answer>(
        (h, { complete, open, onOpen, onSettled }) =>
            QuestionView(h, {
                props: {
                    open,
                    content: { ...text, answers: answers.map((answer) => ({ ...answer, effect: 'effect' in answer ? Effect.flatMap(answer.effect, complete) : complete(answer.value) })), ...(form !== undefined && { drawForm: (question) => form(question, (value) => Message.Submitted({ effect: complete(value) })) }) },
                },
                onEmit: { Pressed: () => undefined, Dismissed: ({ reason }) => onOpen(false, reason), Settled: (event) => onSettled(event.open) },
            }),
        dismissValue === undefined ? {} : { dismiss: () => Effect.succeedSome(dismissValue) },
    );

class AskQuestion extends Command.Service<AskQuestion>()('@rasm/web-ui/overlays/question/AskQuestion', { args: { question: Schema.declare((value: unknown): value is AskedQuestion<unknown> => Predicate.hasProperty(value, 'answers')) }, success: Schema.Any }) {
    static readonly layer = this.toLayer(
        Effect.map(
            AtomRegistry.AtomRegistry,
            (registry) =>
                ({ question }) =>
                    ask(question).pipe(Effect.orDie, Effect.provideService(AtomRegistry.AtomRegistry, registry)),
        ),
    );
}

const command = <Msg>({ answers, ...text }: OverlayText & { readonly answers: readonly (AnswerOption & ({ readonly message?: Msg } | { readonly effect: Effect.Effect<Msg, string> }))[] }) =>
    AskQuestion.make({ question: { ...text, dismissValue: Component.noop, answers: answers.map((answer) => ('effect' in answer ? answer : { ...answer, value: answer.message ?? Component.noop })) } }).pipe(Command.map((message: Msg) => message));

const drawQuestion = <Answer, Msg>(h: Html.H<Msg>, { key, answers, onAnswer, ...text }: QuestionText & { readonly key?: string; readonly answers: readonly (AnswerOption & { readonly value: Answer })[]; readonly onAnswer: (value: Answer) => Msg }) =>
    QuestionView(h, { key, props: { content: { ...text, answers } }, onEmit: { Pressed: ({ index }) => onAnswer(Array.getUnsafe(answers, index).value), Dismissed: () => undefined, Settled: () => undefined } });

const Question = Object.assign(drawQuestion, { ask, command, layer: AskQuestion.layer });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Question };
