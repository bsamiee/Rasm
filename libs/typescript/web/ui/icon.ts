import type { SpriteRef } from '@rasm/iconography/sprite-ref';
import { Match, Record } from 'effect';
import type { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icon = <Msg>(
    h: Html.H<Msg>,
    icon: IconNode | SpriteRef,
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
            Match.when({ href: Match.string, viewBox: Match.string }, ({ href, viewBox }) => h.svg.class(className).attr('viewBox', viewBox).children(h.use.attr('href', href))),
            Match.orElse((nodes) =>
                h.svg
                    .class('lucide', className)
                    .attrs({ viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': `${strokeWidth}`, 'stroke-linecap': 'round', 'stroke-linejoin': 'round' })
                    .children(...nodes.map(([tag, nodeAttrs]) => h.el(tag).attrs(Record.map(nodeAttrs, (value) => value?.toString())))),
            ),
        )
        .attrs({ width: `${width}`, height: `${height}`, ...(label === undefined ? { 'aria-hidden': 'true' } : { role: 'img', 'aria-label': label }), ...attrs });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
