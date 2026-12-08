import { OpenTui } from '@effect/ui-opentui';
import { Format } from '@rasm/format/format';
import cliSpinners from 'cli-spinners';
import { Array, Schema, Stream, Struct } from 'effect';
import { Subscription, UiSchema } from 'effect/ui';
import { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({});

// --- [MODELS] --------------------------------------------------------------------------

const State = Schema.TaggedUnion({ Running: { spinner: Schema.Literals(Struct.keys(cliSpinners)) }, Measured: { value: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) } });

const Message = UiSchema.TaggedEnum({ Ticked: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const component = OpenTui.component({
    name: 'Progress',
    props: Schema.Struct({ state: State, label: Schema.optionalKey(Schema.String) }),
    model: Schema.Int,
    message: Message,
    reads: { theme: Theme.shared },
}).make({
    init: () => 0,
    update: ($) => $.model + 1,
    subscriptions: ({ props }) => [State.match(props.state, { Running: ({ spinner }) => Subscription.make('@rasm/tui/Progress', spinner, (held) => Stream.tick(cliSpinners[held].interval).pipe(Stream.as(Message.Ticked()))), Measured: () => undefined })],
    view: (h, frame) => {
        const { theme } = h.reads;
        const label = h.props.label !== undefined && h.text.style(theme.text('secondary')).children(h.props.label);
        return h.box.style({ flexDirection: 'row', gap: 1 }).children(
            State.match(h.props.state, {
                Running: ({ spinner }) => [h.text.style(theme.text('accent')).children(Array.getUnsafe(cliSpinners[spinner].frames, frame % cliSpinners[spinner].frames.length)), label],
                Measured: ({ value }) => [
                    label,
                    h.slider.style({ orientation: 'horizontal', flexGrow: 1, height: 1, min: 0, max: 1, foregroundColor: theme.color('accent'), backgroundColor: theme.color('surface') }).value(value),
                    h.text.style(theme.text('foreground')).children(format.number(value, { style: 'percent' })),
                ],
            }),
        );
    },
});

const Progress = Object.assign(component, { State });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Progress };
