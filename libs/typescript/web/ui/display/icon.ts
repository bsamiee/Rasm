import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Match, Record, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LUCIDE = { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': '2', 'stroke-linecap': 'round', 'stroke-linejoin': 'round' } as const;

const ESCAPE_CSS_URL = /["\\\n\r\f]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Nodes: Schema.Codec<IconNode> = Schema.Tuple([Schema.String, Schema.Record(Schema.String, Schema.UndefinedOr(Schema.Union([Schema.String, Schema.Finite])))]).pipe(Schema.mutable, Schema.Array, Schema.mutable);

class Mask extends Schema.Opaque<Mask>()(Schema.TaggedStruct('Mask', { url: Schema.String })) {}

const isSpriteSymbol = Schema.is(SpriteSymbol);

const isMask = Schema.is(Mask);

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderIcon = Match.type<IconNode | SpriteSymbol | Mask>().pipe(
    Match.when(isSpriteSymbol, (symbol) => (h: Html.H<never>, common: Html.Attributes) => h.svg.attrs({ ...common, viewBox: symbol.viewBox.join(' ') }).children(h.use.attr('href', symbol.href))),
    Match.when(isMask, (mask) => (h: Html.H<never>, common: Html.Attributes) => h.span.attrs({ ...common, 'data-icon-mask': '' }).style({ '--icon-mask': `url("${mask.url.replaceAll(ESCAPE_CSS_URL, (character) => `\\${character.charCodeAt(0).toString(16)} `)}")` })),
    Match.orElse(
        (nodes) => (h: Html.H<never>, common: Html.Attributes) =>
            h.svg
                .class('lucide')
                .attrs({ ...LUCIDE, ...common })
                .children(nodes.map(([tag, attributes]) => h.el(tag).attrs(Record.map(attributes, (value) => value?.toString())))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icon = Object.assign(
    Html.component({
        name: 'Icon',
        props: Schema.Struct({ icon: Schema.Union([Nodes, SpriteSymbol, Mask]), label: Schema.optional(Schema.String), directional: Schema.optional(Schema.Boolean) }),
        model: Schema.Null,
        message: Schema.Never,
    }).make({
        init: () => null,
        update: ($) => $.model,
        view: (h) => {
            const { icon, label, directional } = h.props;
            return renderIcon(icon)(h, {
                'data-icon': '',
                'data-directional': directional === true ? '' : undefined,
                'aria-hidden': label === undefined ? 'true' : undefined,
                role: label === undefined ? undefined : 'img',
                'aria-label': label,
            });
        },
    }),
    { Mask },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
