import { LayoutTransition } from '@rasm/web-motion/layout-transition';
import { Presence } from '@rasm/web-motion/presence';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reversed: {}, Removed: {}, Grown: {}, Chosen: { tile: Schema.String }, Settled: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Tiles = Presence.of({ item: Schema.String, key: (tile) => tile });

const Board = Html.component({ name: 'Board', props: LayoutTransition.Options, model: Schema.Struct({ tiles: Schema.Array(Schema.String), chosen: Schema.String, grown: Schema.Boolean }), message: Message }).make({
    init: () => ({ tiles: ['Plan', 'Section', 'Elevation', 'Detail'], chosen: 'Plan', grown: false }),
    update: { Reversed: ($) => $.evolve({ tiles: (tiles) => tiles.toReversed() }), Removed: ($) => $.evolve({ tiles: (tiles) => tiles.slice(1) }), Grown: ($) => $.evolve({ grown: (grown) => !grown }), Chosen: ($, { tile }) => $.evolve({ chosen: tile }), Settled: ($) => $.model },
    view: (h, { tiles, chosen, grown }) =>
        h.div.children(
            h.button.on('click', Message.Reversed()).children('Reverse'),
            h.button.on('click', Message.Removed()).children('Remove the first'),
            h.button.on('click', Message.Grown()).children('Grow the plan'),
            Tiles(h, {
                props: { items: tiles },
                onEmit: { Settled: () => Message.Settled() },
                view: (presence) =>
                    h.ul
                        .style({ display: 'flex', gap: '20px', margin: '0', padding: '0', listStyle: 'none', inlineSize: '640px', blockSize: '160px' })
                        .onMount(LayoutTransition({ select: ':scope > li, [data-layout-id]', ...h.props }))
                        .children(
                            presence.items.map((entry) =>
                                presence
                                    .item(h.li.key(entry.key), entry)
                                    .style({ position: 'relative', flex: 'none', inlineSize: grown && entry.item === 'Plan' ? '200px' : '100px', blockSize: grown && entry.item === 'Plan' ? '120px' : '60px', background: 'var(--color-panel, silver)' })
                                    .children(
                                        h.button.on('click', Message.Chosen({ tile: entry.item })).children(entry.item),
                                        entry.item === chosen
                                            ? h.span.attrs({ ...LayoutTransition.identity('marker'), role: 'img', 'aria-label': 'Chosen' }).style({ position: 'absolute', insetBlockEnd: '0', insetInlineStart: '0', inlineSize: '100px', blockSize: '4px', background: 'var(--color-accent-fill, teal)' })
                                            : undefined,
                                    ),
                            ),
                        ),
            }),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const LayoutTransitionCases = Case.make(Board, { reorder: { props: { pin: true } }, scale: { props: LayoutTransition.Options.make({ size: 'scale' }) }, reflow: { props: LayoutTransition.Options.make({ size: 'reflow' }) }, arc: { props: { arc: { strength: 0.4 } } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { LayoutTransitionCases };
