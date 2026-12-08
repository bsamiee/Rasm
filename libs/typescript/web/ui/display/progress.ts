import { Schema, Struct } from 'effect';
import type { Component } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Progress as KitProgress, Meter, MeterProps, ProgressProps } from 'effect/ui/kit';

// --- [OPERATIONS] ----------------------------------------------------------------------

const anatomy =
    <Msg>(h: Html.H<Msg>, label: string) =>
    (bar: Pick<Component.Headless.Parts<typeof Meter>, 'root' | 'label' | 'value' | 'track' | 'indicator'>) =>
        bar.root(h.div.attr('data-progress', '')).children(bar.label(h.span.attr('data-progress-label', '')).children(label), bar.value(h.span.attr('data-progress-value', '')), bar.track(h.div.attr('data-progress-track', '')).children(bar.indicator(h.div.attr('data-progress-indicator', ''))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Progress = Object.assign(
    Html.component({
        name: 'DisplayProgress',
        props: Schema.Struct({ ...ProgressProps.fields, label: Schema.String }),
        model: Schema.Null,
        message: Schema.Never,
    }).make({
        init: () => null,
        update: ($) => $.model,
        view: (h) => KitProgress(h, { props: Struct.pick(h.props, Struct.keys(ProgressProps.fields)), view: anatomy(h, h.props.label) }),
    }),
    {
        Meter: Html.component({
            name: 'DisplayMeter',
            props: Schema.Struct({ ...MeterProps.fields, label: Schema.String }),
            model: Schema.Null,
            message: Schema.Never,
        }).make({
            init: () => null,
            update: ($) => $.model,
            view: (h) => Meter(h, { props: Struct.pick(h.props, Struct.keys(MeterProps.fields)), view: anatomy(h, h.props.label) }),
        }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Progress };
