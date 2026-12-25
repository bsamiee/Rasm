import { translate } from '@rasm/intl/translate';
import { track } from '@rasm/web-interaction/track';
import { Array, Effect, Option, Schema, Struct, UndefinedOr } from 'effect';
import { Command, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Popover, PopoverProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { HeadingLevel } from '#/heading-level';
import { LocaleProvider, type Localized } from '#/localization';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { back: 'Back', next: 'Next', done: 'Done' }, { ar: { back: 'السابق', next: 'التالي', done: 'تم' }, fa: { back: 'قبلی', next: 'بعدی', done: 'پایان' } });

// --- [TYPES] ---------------------------------------------------------------------------

const Outcome = Schema.Literals(['finished', 'dismissed']);

const Direction = Schema.Literals([1, -1]);

const Message = UiSchema.TaggedEnum({ RequestedStep: { start: Schema.Int, direction: Direction }, FoundStep: { step: Schema.NullOr(Schema.Int), direction: Direction }, Dismissed: {} });

const Events = UiSchema.TaggedEnum({ Stepped: { step: Schema.NullOr(Schema.Int), outcome: Schema.optionalKey(Outcome) } });

interface Step<Msg, R> extends Pick<(typeof PopoverProps)['Type'], 'side' | 'align'> {
    readonly target: string;
    readonly title: string;
    readonly children: () => View.Input<Msg, R>;
}

interface Options<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly steps: Array.NonEmptyReadonlyArray<Step<Msg, R>>;
    readonly step?: number | null | undefined;
    readonly onStep?: ((step: number | null, outcome?: (typeof Outcome)['Type']) => Msg) | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const TitleRef = Html.ref('TourTitle', 'h2');

const StatefulPopover = decorate(popup(Popover, PopoverProps.mapFields(Struct.assign(popup.fields))));

const FindStep = Command.make('TourFindStep', { args: { targets: Schema.Array(Schema.String), start: Schema.Int, direction: Direction }, mode: 'switch' }, ({ targets, start, direction }) =>
    Effect.sync(() => {
        const remaining = direction === 1 ? Array.drop(targets, start) : Array.take(targets, start + 1).toReversed();
        const distance = remaining.findIndex((target) => document.getElementById(target)?.checkVisibility() === true);
        document.getElementById(remaining[distance] ?? '')?.scrollIntoView({ block: 'center', inline: 'nearest' });
        return Message.FoundStep({ step: distance === -1 ? null : start + direction * distance, direction });
    }),
);

const AnchorSpotlight = Mount.makeStream('TourAnchorSpotlight', { args: { target: Schema.String } }, (node: HTMLElement, args, changes) => {
    const getStyle = (target: string | undefined) => node.ownerDocument.getElementById(target ?? '')?.style;
    return track<{ readonly target: string }, string | undefined, never>(
        {
            initial: undefined,
            listeners: [],
            onFlush: (_, { target }) => ({ state: target }),
            draw: (target, previousTarget) => {
                (target === previousTarget ? undefined : getStyle(previousTarget))?.removeProperty('anchor-name');
                getStyle(target)?.setProperty('anchor-name', '--tour-target');
            },
        },
        args,
        changes,
    );
});

const Tour = Html.component({ name: 'Tour', props: Schema.Struct({ targets: Schema.Array(Schema.String), step: Schema.optional(Schema.NullOr(Schema.Int)) }), model: Schema.Struct({ currentStep: Schema.NullOr(Schema.Int), latestStep: Schema.Int }), message: Message, events: Events, restore: false }).make({
    init: ($) => {
        const { targets, step = 0 } = $.props;
        return step === null ? { currentStep: null, latestStep: 0 } : $.set({ currentStep: null, latestStep: step }).run(FindStep.make({ targets, start: step, direction: 1 }));
    },
    onPropsChange: ({ step }, previous) => (step === previous.step ? undefined : UndefinedOr.map(step, (next) => (next === null ? Message.FoundStep({ step: next, direction: -1 }) : Message.RequestedStep({ start: next, direction: 1 })))),
    update: {
        RequestedStep: ($, { start, direction }) => (start === $.model.currentStep ? $.model : $.run(FindStep.make({ targets: $.props.targets, start, direction }))),
        FoundStep: ($, { step, direction }) => {
            const { currentStep, latestStep } = $.model;
            const isClosedByOwner = $.props.step === null;
            const finish = () => $.set({ currentStep: null, latestStep }).emit(...(isClosedByOwner ? [] : [Events.Stepped({ step: null, outcome: 'finished' })]));
            return step === currentStep || (step === null && direction === -1 && !isClosedByOwner)
                ? $.model
                : Option.match(Option.fromNullishOr(step), {
                      onNone: finish,
                      onSome: (next: number) =>
                          $.set({ currentStep: next, latestStep: next })
                              .run(Command.asNoop(HtmlCommand.Focus.make({ ref: TitleRef, options: { preventScroll: true } })))
                              .emit(Events.Stepped({ step: next })),
                  });
        },
        Dismissed: ($) => $.set({ ...$.model, currentStep: null }).emit(Events.Stepped({ step: null, outcome: 'dismissed' })),
    },
    parts: (p, { currentStep, latestStep }) => {
        const { targets } = p.props;
        return p.child(StatefulPopover, {
            props: { open: currentStep !== null, anchor: targets[latestStep], collisionPadding: 0 },
            onEmit: { RequestedOpen: () => undefined, RequestedClose: ({ reason }) => (reason === 'outside-press' || reason === 'focus-out' ? undefined : Message.Dismissed()), Settled: () => undefined },
            parts: (popover) => ({
                ...popover,
                step: latestStep,
                title: p.part(popover.title, (b) => b.ref(TitleRef).attr('tabindex', '-1')),
                spotlight: p.part('div', (b) => b.onMount(AnchorSpotlight({ target: targets[latestStep] ?? '' }))),
                back: p.part('button', (b) => b.attr('type', 'button').on('click', () => Message.RequestedStep({ start: latestStep - 1, direction: -1 }))),
                next: p.part('button', (b) => b.attr('type', 'button').on('click', () => Message.RequestedStep({ start: latestStep + 1, direction: 1 }))),
            }),
        });
    },
});

const DecoratedTour = decorate(Tour, 'Tour');

const OverlayTour = <Msg, R = never>(h: Localized<Msg>, options: Options<Msg, R>) => {
    const { key, label, steps, onStep } = options;
    const text = texts(h.reads.locale);
    const sharedText = LocaleProvider.text(h.reads.locale);
    return HeadingLevel(h, {
        ...(key !== undefined && { key }),
        view: ({ heading }) =>
            DecoratedTour(h, {
                ...(key !== undefined && { key }),
                props: { targets: steps.map(Struct.get('target')), step: options.step },
                onEmit: { Stepped: ({ step, outcome }) => onStep?.(step, outcome) },
                view: (tour) => {
                    const { title, children } = steps[tour.step] ?? steps[0];
                    const position = sharedText.position({ position: tour.step + 1, count: steps.length });
                    return h.span
                        .style({ display: 'contents' })
                        .children(
                            tour
                                .portal(h.div)
                                ?.children(
                                    tour.spotlight(h.div),
                                    tour
                                        .positioner(h.div)
                                        .children(
                                            tour
                                                .popup(decorate(h.div, 'popup', Struct.pick(options, ['size', 'tone', 'variant', 'density', 'scheme'])))
                                                .children(
                                                    h.p.attrs({ class: 'part-description part-Tour-position' }).children(`${label}, `, position),
                                                    tour.title(heading).children(title),
                                                    children(),
                                                    h.div
                                                        .class('part-Tour-actions')
                                                        .children(
                                                            tour.close(decorate(h.button, 'button', { variant: 'ghost', size: 's' })).children(sharedText.close),
                                                            tour.step === 0 ? undefined : tour.back(decorate(h.button, 'button', { size: 's' })).children(text.back),
                                                            tour.next(decorate(h.button, 'button', { variant: 'solid', size: 's' })).children(tour.step + 1 === steps.length ? text.done : text.next),
                                                        ),
                                                ),
                                        ),
                                ),
                        );
                },
            }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayTour };
