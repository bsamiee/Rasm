import { Array, Effect, Match, Option, type Schema, type Semaphore } from 'effect';
import { Command, type Component, type Validation } from 'effect/ui';
import { TuiError } from '#/errors';
import { TuiOverlay } from '#/overlay';
import { defineForm } from '#/widgets/define-form';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Parameters<typeof defineForm>[0];

type Form<F extends Fields> = ReturnType<typeof defineForm<F>>;

interface Entry<F extends Fields, Submitted> extends Pick<Component.Props<Form<F>>, 'initial'> {
    readonly fields: F;
    readonly validation?: Validation.Options | undefined;
    readonly submit: { readonly label: string; readonly value: (values: Extract<Component.Events<Form<F>>, { readonly _tag: 'Submitted' }>['values']) => Submitted };
}

interface Question<Answers extends readonly unknown[], F extends Fields, Submitted, Dismissed> extends Pick<Component.Props<Form<F>>, 'description' | 'filter' | 'focus' | 'layout'>, Schema.Struct.Type<typeof TuiOverlay.Presentation.fields> {
    readonly lane?: Semaphore.Semaphore | undefined;
    readonly title?: string | undefined;
    readonly answers?: { readonly [Index in keyof Answers]: NonNullable<Component.Props<Form<F>>['answers']>[number] & { readonly value: Answers[Index] } } | undefined;
    readonly form?: Entry<F, Submitted> | undefined;
    readonly dismissed?: Dismissed | undefined;
    readonly disablePointerDismissal?: boolean | undefined;
}

type Answerable<Answer> = [Answer] extends [never] ? { readonly 'a question takes answers, a form or an answer for its dismissal': true } : unknown;

// --- [OPERATIONS] ----------------------------------------------------------------------

const TuiQuestion = {
    ask: <const Answers extends readonly unknown[] = readonly [], const F extends Fields = Record<never, never>, Submitted = never, Dismissed = never>({
        title,
        kind,
        placement,
        lane,
        form,
        answers,
        dismissed,
        disablePointerDismissal = form !== undefined,
        ...props
    }: Question<Answers, F, Submitted, Dismissed> & Answerable<Answers[number] | Submitted | Dismissed>): Effect.Effect<Answers[number] | Submitted | Dismissed, never, TuiOverlay> => {
        const dismissal: Option.Option<Answers[number] | Submitted | Dismissed> = Option.fromUndefinedOr(dismissed);
        const open = <const G extends Fields>({ fields, validation, initial, submit }: Pick<Entry<G, Submitted>, 'fields' | 'validation' | 'initial'> & { readonly submit?: Entry<G, Submitted>['submit'] | undefined }) => {
            const content = defineForm(fields, validation);
            return TuiOverlay.use((overlay) =>
                overlay.open({
                    kind,
                    placement,
                    lane,
                    box: { title, wide: form !== undefined || props.filter !== undefined || props.layout === 'list' },
                    content,
                    props: { ...props, answers, initial, submit: submit?.label },
                    resolve: (event): Option.Option<Answers[number] | Submitted | Dismissed> =>
                        Match.valueTags(event, { Answered: ({ index }) => Option.map(Array.get(answers ?? [], index), ({ value }) => value), Submitted: ({ values }) => Option.map(Option.fromUndefinedOr(submit), ({ value }) => value(values)), Cancelled: () => dismissal }),
                    close: (reason) => Effect.succeed(Option.filter(dismissal, () => reason === 'escape-key' || !disablePointerDismissal)),
                }),
            );
        };
        const reachable = form !== undefined || Option.isSome(dismissal) || answers?.some(({ disabled }) => disabled !== true) === true;
        const asked = form === undefined ? open({ fields: {} }) : open(form);
        return reachable ? asked : Effect.die(TuiError.of({ _tag: 'Unanswerable' }, title ?? props.description ?? 'question'));
    },
    issue: <const Answers extends readonly unknown[] = readonly [], const F extends Fields = Record<never, never>, Submitted = never, Dismissed = never>(question: Question<Answers, F, Submitted, Dismissed> & Answerable<Answers[number] | Submitted | Dismissed>) =>
        Command.make('@rasm/tui/Question', {}, () => TuiQuestion.ask(question)).make(),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiQuestion };
