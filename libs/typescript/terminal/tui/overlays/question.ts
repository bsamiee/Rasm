import { Array, Effect, Match, Option, type Schema } from 'effect';
import { Command, type Component, type Validation } from 'effect/ui';
import { TuiOverlay } from '#/overlay';
import { defineForm } from '#/widgets/define-form';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Parameters<typeof defineForm>[0];

type Form<F extends Fields> = ReturnType<typeof defineForm<F>>;

interface Entry<F extends Fields, Submitted> extends Pick<Component.Props<Form<F>>, 'initial'> {
    readonly fields: F;
    readonly validation?: Validation.Options | undefined;
    readonly submit?: { readonly label: string; readonly value: (values: Extract<Component.Events<Form<F>>, { readonly _tag: 'Submitted' }>['values']) => Submitted } | undefined;
}

interface Question<Answers extends readonly unknown[], F extends Fields, Submitted, Dismissed> extends Pick<Component.Props<Form<F>>, 'description' | 'filter' | 'focus'>, Schema.Struct.Type<typeof TuiOverlay.Presentation.fields> {
    readonly title?: string | undefined;
    readonly answers?: { readonly [Index in keyof Answers]: NonNullable<Component.Props<Form<F>>['answers']>[number] & { readonly value: Answers[Index] } } | undefined;
    readonly form?: Entry<F, Submitted> | undefined;
    readonly dismissed?: Dismissed | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const TuiQuestion = {
    ask: <const Answers extends readonly unknown[] = readonly [], const F extends Fields = Record<never, never>, Submitted = never, Dismissed = never>({
        title,
        kind,
        placement,
        form,
        answers,
        dismissed,
        ...props
    }: Question<Answers, F, Submitted, Dismissed>): Effect.Effect<Answers[number] | Submitted | Dismissed, never, TuiOverlay> => {
        const cancelled: Option.Option<Answers[number] | Submitted | Dismissed> = Option.fromUndefinedOr(dismissed);
        const open = <const G extends Fields>({ fields, validation, initial, submit }: Entry<G, Submitted>) => {
            const content = defineForm(fields, validation);
            return TuiOverlay.use((overlay) =>
                overlay.open({
                    kind,
                    placement,
                    box: { title, wide: form !== undefined || props.filter !== undefined },
                    content,
                    props: { ...props, answers, initial, submit: submit?.label },
                    resolve: (event): Option.Option<Answers[number] | Submitted | Dismissed> =>
                        Match.valueTags(event, { Answered: ({ index }) => Option.map(Array.get(answers ?? [], index), ({ value }) => value), Submitted: ({ values }) => Option.map(Option.fromUndefinedOr(submit), ({ value }) => value(values)), Cancelled: () => cancelled }),
                    close: () => Effect.succeed(cancelled),
                }),
            );
        };
        return form === undefined ? open({ fields: {} }) : open(form);
    },
    issue: <const Answers extends readonly unknown[] = readonly [], const F extends Fields = Record<never, never>, Submitted = never, Dismissed = never>(question: Question<Answers, F, Submitted, Dismissed>) => Command.make('@rasm/tui/Question', {}, () => TuiQuestion.ask(question)).make(),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiQuestion };
