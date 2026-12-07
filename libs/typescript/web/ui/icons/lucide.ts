import { Record, Result } from 'effect';
import type { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Lucide = <Msg>(
    h: Html.H<Msg>,
    nodes: IconNode,
    options: {
        readonly size?: number | undefined;
        readonly strokeWidth?: number | undefined;
        readonly className?: string | undefined;
        readonly label?: string | undefined;
        readonly attrs?: Record.ReadonlyRecord<string, string> | undefined;
    } = {},
) => {
    const { size = 24, strokeWidth = 2, className, label, attrs } = options;
    const svgAttrs: Record.ReadonlyRecord<string, string> = {
        width: `${size}`,
        height: `${size}`,
        viewBox: '0 0 24 24',
        fill: 'none',
        stroke: 'currentColor',
        'stroke-width': `${strokeWidth}`,
        'stroke-linecap': 'round',
        'stroke-linejoin': 'round',
        ...(label === undefined ? { 'aria-hidden': 'true', focusable: 'false' } : { role: 'img', 'aria-label': label }),
        ...attrs,
    };
    return h.svg
        .class('lucide', className)
        .attrs(svgAttrs)
        .children(...nodes.map(([tag, nodeAttrs]) => h.el(tag).attrs(Record.filterMap(nodeAttrs, (value) => (value === undefined ? Result.failVoid : Result.succeed(`${value}`))))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lucide };
