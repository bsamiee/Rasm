import { Record, Result } from 'effect';
import type { Html } from 'effect/ui/html';
import type { IconNode, SVGProps } from 'lucide';

// --- [TYPES] ---------------------------------------------------------------------------

interface IconOptions {
    readonly size?: number | undefined;
    readonly strokeWidth?: number | undefined;
    readonly className?: string | undefined;
    readonly label?: string | undefined;
    readonly attrs?: Record.ReadonlyRecord<string, string> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stringifyAttrs = (attrs: SVGProps): Record.ReadonlyRecord<string, string> => Record.filterMap(attrs, (value) => (value === undefined ? Result.failVoid : Result.succeed(`${value}`)));

const renderChild = <Msg>(h: Html.H<Msg>, [tag, attrs]: IconNode[number]) => {
    const normalized = stringifyAttrs(attrs);
    switch (tag) {
        case 'path': {
            return h.path.attrs(normalized);
        }
        case 'circle': {
            return h.circle.attrs(normalized);
        }
        case 'ellipse': {
            return h.ellipse.attrs(normalized);
        }
        case 'line': {
            return h.line.attrs(normalized);
        }
        case 'polyline': {
            return h.polyline.attrs(normalized);
        }
        case 'polygon': {
            return h.polygon.attrs(normalized);
        }
        case 'rect': {
            return h.rect.attrs(normalized);
        }
        default: {
            return h.el(tag).attrs(normalized);
        }
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Lucide = <Msg>(h: Html.H<Msg>, nodes: IconNode, options: IconOptions = {}) => {
    const { size = 24, strokeWidth = 2, className, label, attrs } = options;
    const baseAttrs: Record.ReadonlyRecord<string, string> = {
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
        .attrs(baseAttrs)
        .children(...nodes.map((node) => renderChild(h, node)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { type IconOptions, Lucide };
