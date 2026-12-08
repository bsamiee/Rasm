import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Match, Record, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LUCIDE = { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': '2', 'stroke-linecap': 'round', 'stroke-linejoin': 'round' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Nodes: Schema.Codec<IconNode> = Schema.Tuple([Schema.String, Schema.Record(Schema.String, Schema.UndefinedOr(Schema.Union([Schema.String, Schema.Finite])))]).pipe(Schema.mutable, Schema.Array, Schema.mutable);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icon = Html.component({
    name: 'Icon',
    props: Schema.Struct({ icon: Schema.Union([Nodes, SpriteSymbol]), label: Schema.optional(Schema.String) }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { icon, label } = h.props;
        return Match.value(icon)
            .pipe(
                Match.when(Schema.is(SpriteSymbol), (symbol) => h.svg.attr('viewBox', symbol.viewBox.toViewBox()).children(h.use.attr('href', symbol.href))),
                Match.orElse((nodes) =>
                    h.svg
                        .class('lucide')
                        .attrs(LUCIDE)
                        .children(nodes.map(([tag, attributes]) => h.el(tag).attrs(Record.map(attributes, (value) => value?.toString())))),
                ),
            )
            .attrs({ 'data-icon': '', ...(label === undefined ? { 'aria-hidden': 'true' } : { role: 'img', 'aria-label': label }) });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
