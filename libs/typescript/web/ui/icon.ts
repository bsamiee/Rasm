import type { SpriteRef } from '@rasm/iconography/sprite-ref';
import { Record, Result } from 'effect';
import type { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';

// --- [TYPES] ---------------------------------------------------------------------------

interface BaseOptions {
    readonly size?: number | undefined;
    readonly className?: string | undefined;
    readonly label?: string | undefined;
    readonly attrs?: Record.ReadonlyRecord<string, string> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const svgAttrs = (width: number, height: number, label: string | undefined, extra: Record.ReadonlyRecord<string, string>, attrs?: Record.ReadonlyRecord<string, string>): Record.ReadonlyRecord<string, string> => ({
    width: `${width}`,
    height: `${height}`,
    ...extra,
    ...(label === undefined ? { 'aria-hidden': 'true', focusable: 'false' } : { role: 'img', 'aria-label': label }),
    ...attrs,
});

const lucide = <Msg>(h: Html.H<Msg>, nodes: IconNode, { size = 24, strokeWidth = 2, className, label, attrs }: BaseOptions & { readonly strokeWidth?: number | undefined } = {}) =>
    h.svg
        .class('lucide', className)
        .attrs(svgAttrs(size, size, label, { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': `${strokeWidth}`, 'stroke-linecap': 'round', 'stroke-linejoin': 'round' }, attrs))
        .children(...nodes.map(([tag, nodeAttrs]) => h.el(tag).attrs(Record.filterMap(nodeAttrs, (value) => (value === undefined ? Result.failVoid : Result.succeed(`${value}`))))));

const sprite = <Msg>(h: Html.H<Msg>, ref: SpriteRef, { size = 24, width = size, height = size, className, label, attrs }: BaseOptions & { readonly width?: number | undefined; readonly height?: number | undefined } = {}) =>
    h.svg
        .class(className)
        .attrs(svgAttrs(width, height, label, { viewBox: ref.viewBox }, attrs))
        .children(h.use.attr('href', ref.href));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icon = { lucide, sprite } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
