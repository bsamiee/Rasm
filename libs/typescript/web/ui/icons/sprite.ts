import type { Record } from 'effect';
import type { Html } from 'effect/ui/html';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SpriteIcon = <Msg>(
    h: Html.H<Msg>,
    ref: { readonly href: string; readonly viewBox?: string | undefined },
    options: {
        readonly size?: number | undefined;
        readonly width?: number | undefined;
        readonly height?: number | undefined;
        readonly className?: string | undefined;
        readonly label?: string | undefined;
        readonly attrs?: Record.ReadonlyRecord<string, string> | undefined;
    } = {},
) => {
    const { size = 24, width = size, height = size, className, label, attrs } = options;
    const svgAttrs: Record.ReadonlyRecord<string, string> = {
        width: `${width}`,
        height: `${height}`,
        ...(ref.viewBox === undefined ? {} : { viewBox: ref.viewBox }),
        ...(label === undefined ? { 'aria-hidden': 'true', focusable: 'false' } : { role: 'img', 'aria-label': label }),
        ...attrs,
    };
    return h.svg.class(className).attrs(svgAttrs).children(h.use.attr('href', ref.href));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteIcon };
