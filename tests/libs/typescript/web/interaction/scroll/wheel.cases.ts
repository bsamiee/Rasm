import { Wheel } from '@rasm/web-interaction/scroll/wheel';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Turned: { event: Wheel.Event } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = Wheel.Event.match({ Moved: ({ axis, travel, by }) => `${axis} ${travel} (${by})`, Ended: ({ axis, travel }) => `${axis} ended ${travel}` });

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetPager = Html.component({ name: 'SheetPager', props: Schema.Struct({ ...Wheel.Args.fields, dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }), model: Schema.Array(Schema.String), message: Message }).make({
    init: () => [],
    update: { Turned: ($, { event }) => [...$.model, describe(event)] },
    view: (h, log) => {
        const { dir = 'ltr', ...args } = h.props;
        return h.div
            .attr('dir', dir)
            .style({ minBlockSize: '1600px', lineHeight: '20px' })
            .children(
                h.section
                    .attr('aria-label', 'Sheets')
                    .style({ inlineSize: '300px', blockSize: '200px', outline: '1px solid' })
                    .onMount(Wheel(args).pipe(Mount.map((event) => Message.Turned({ event }))))
                    .children(
                        h.div
                            .attrs({ 'data-testid': 'notes', tabindex: '0' })
                            .style({ blockSize: '100px', overflow: 'auto' })
                            .children(h.div.style({ blockSize: '150px' }).children('Notes')),
                    ),
                h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const WheelCases = Case.make(SheetPager, { sheets: { props: { step: 40 } }, lines: { props: {} }, last: { props: { towards: ['block-start'], step: 40 } }, mirrored: { props: { step: 40, dir: 'rtl' } }, focused: { props: { step: 40, focused: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WheelCases };
