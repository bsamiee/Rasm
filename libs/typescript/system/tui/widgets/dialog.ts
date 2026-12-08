import type { OpenTui } from '@effect/ui-opentui';
import type { Theme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Dialog = <Msg, R = never>(h: OpenTui.H<Msg>, { theme, title, width, content }: { readonly theme: Theme; readonly title?: string | undefined; readonly width?: number | `${number}%` | undefined; readonly content: OpenTui.NoTextInput<Msg, R> }) =>
    h.box.style({ position: 'absolute', top: 0, left: 0, width: '100%', height: '100%', zIndex: 1, backgroundColor: theme.color('scrim'), justifyContent: 'center', alignItems: 'center' }).children(
        h.box
            .style({ ...theme.frame({ ground: 'overlay', focused: true }), width, flexDirection: 'column', padding: 1, gap: 1 })
            .title(title)
            .children(content),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialog };
