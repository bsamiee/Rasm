import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { InputXyPad } from '@rasm/web-ui/input/xy-pad';
import { Localized } from '@rasm/web-ui/localized';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });
const Span = Schema.Tuple([Schema.Finite, Schema.Finite]);
const Region = Schema.Struct({ x: Span, y: Span });

const Message = UiSchema.TaggedEnum({ Moved: { point: Point }, Saved: { point: Point }, Cropped: { region: Region }, SavedCrop: { region: Region } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatRegion = (region: typeof Region.Type) => `${region.x.join('-')} by ${region.y.join('-')}`;

// --- [FIXTURES] ------------------------------------------------------------------------

const percentScale = NumericScale.make({ minimum: 0, maximum: 100, step: 5 });

const xAxis = { label: 'Across', scale: percentScale };
const yAxis = { label: 'Down', scale: percentScale, reversed: true };

const FocalPoint = Html.component({ name: 'FocalPoint', props: Schema.Struct({ crops: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ point: Point, region: Region, saves: Schema.Array(Schema.String) }), message: Message, reads: Localized.reads }).make({
    init: () => ({ point: { x: 50, y: 25 }, region: { x: [20, 60], y: [20, 60] } as const, saves: [] }),
    update: { Moved: ($, { point }) => $.evolve({ point }), Saved: ($, { point }) => $.evolve({ point, saves: (saves) => [...saves, `${point.x}, ${point.y}`] }), Cropped: ($, { region }) => $.evolve({ region }), SavedCrop: ($, { region }) => $.evolve({ region, saves: (saves) => [...saves, formatRegion(region)] }) },
    view: (h, { point, region, saves }) =>
        h.main.children(
            h.props.crops === true
                ? InputXyPad(h, { label: 'Crop', region: true, x: xAxis, y: yAxis, value: region, onUpdate: (next) => Message.Cropped({ region: next }), onCommit: (next) => Message.SavedCrop({ region: next }) })
                : InputXyPad(h, { label: 'Focal point', x: xAxis, y: yAxis, value: point, onUpdate: (next) => Message.Moved({ point: next }), onCommit: (next) => Message.Saved({ point: next }) }),
            h.output.attr('aria-label', 'Value').children(h.props.crops === true ? formatRegion(region) : `${point.x}, ${point.y}`),
            h.output.attr('aria-label', 'Saves').children(saves.join(' | ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const XyPadCases = Case.make(FocalPoint, { point: { props: {} }, crop: { props: { crops: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { XyPadCases };
