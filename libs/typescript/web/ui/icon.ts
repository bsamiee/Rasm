import type { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Array, Match, Record } from 'effect';
import type { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icon = <Msg>(
    h: Html.H<Msg>,
    icon: IconNode | SpriteSymbol,
    {
        size = 24,
        width = size,
        height = size,
        strokeWidth = 2,
        className,
        label,
        attrs,
    }: { readonly size?: number | undefined; readonly width?: number | undefined; readonly height?: number | undefined; readonly strokeWidth?: number | undefined; readonly className?: string | undefined; readonly label?: string | undefined; readonly attrs?: Record.ReadonlyRecord<string, string> | undefined } = {},
) =>
    Match.value(icon)
        .pipe(
            Match.when(Array.isArray<IconNode | SpriteSymbol>, (nodes) =>
                h.svg
                    .class('lucide', className)
                    .attrs({ viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': `${strokeWidth}`, 'stroke-linecap': 'round', 'stroke-linejoin': 'round' })
                    .children(...nodes.map(([tag, nodeAttrs]) => h.el(tag).attrs(Record.map(nodeAttrs, (value) => value?.toString())))),
            ),
            Match.orElse((symbol) => h.svg.class(className).attr('viewBox', symbol.viewBox.toViewBox()).children(h.use.attr('href', symbol.href))),
        )
        .attrs({ width: `${width}`, height: `${height}`, ...(label === undefined ? { 'aria-hidden': 'true' } : { role: 'img', 'aria-label': label }), ...attrs });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
