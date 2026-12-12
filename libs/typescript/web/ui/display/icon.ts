import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Record, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LUCIDE = { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': '2', 'stroke-linecap': 'round', 'stroke-linejoin': 'round' } as const;

const ESCAPE_CSS_URL = /["\\\n\r\f]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Nodes: Schema.Codec<IconNode> = Schema.Tuple([Schema.String, Schema.Record(Schema.String, Schema.UndefinedOr(Schema.Union([Schema.String, Schema.Finite])))]).pipe(Schema.mutable, Schema.Array, Schema.mutable);

const Mask = Schema.TaggedStruct('Mask', { url: Schema.String });

const isSpriteSymbol = Schema.is(SpriteSymbol);

const isMask = Schema.is(Mask);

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
            const common = {
                'data-icon': '',
                'data-directional': directional === true ? '' : undefined,
                'aria-hidden': label === undefined ? 'true' : undefined,
                role: label === undefined ? undefined : 'img',
                'aria-label': label,
            } as const;
            if (isSpriteSymbol(icon)) {
                return h.svg.attrs({ ...common, viewBox: icon.viewBox.join(' ') }).children(h.use.attr('href', icon.href));
            }
            if (isMask(icon)) {
                return h.span.attrs({ ...common, 'data-icon-mask': '' }).style({ '--icon-mask': `url("${icon.url.replaceAll(ESCAPE_CSS_URL, (character) => `\\${character.charCodeAt(0).toString(16)} `)}")` });
            }
            return h.svg
                .class('lucide')
                .attrs({ ...LUCIDE, ...common })
                .children(icon.map(([tag, attributes]) => h.el(tag).attrs(Record.map(attributes, (value) => value?.toString()))));
        },
    }),
    { Mask },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
