import { Stroke } from '@rasm/web-interaction/pointer/stroke';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Drawn: { event: Stroke.Event } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const at = ({ x, y, pressure }: typeof Stroke.Sample.Type) => `${Math.round(x)},${Math.round(y)} at ${pressure}`;
const describe = Stroke.Event.match({ Began: ({ tool, samples }) => `${tool} from ${at(samples[0])}`, Moved: ({ samples }) => `to ${at(samples.at(-1) ?? samples[0])}`, Ended: () => 'done', Cancelled: ({ reason }) => `gone by ${reason}`, Hovered: ({ tool, sample }) => `${tool} over ${at(sample)}` });

// --- [FIXTURES] ------------------------------------------------------------------------

const Markup = Html.component({ name: 'Markup', props: Stroke.Args, model: Schema.Array(Schema.String), message: Message }).make({
    init: () => [],
    update: { Drawn: ($, { event }) => [...$.model, describe(event)] },
    view: (h, log) =>
        h.div.children(
            h.canvas
                .attrs({ role: 'img', 'aria-label': 'Markup' })
                .style({ inlineSize: '300px', blockSize: '200px', outline: '1px solid' })
                .onMount(Stroke(h.props).pipe(Mount.map((event) => Message.Drawn({ event })))),
            h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const StrokeCases = Case.make(Markup, { any: { props: {} }, pen: { props: { tools: ['pen', 'eraser'], hover: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { StrokeCases };
