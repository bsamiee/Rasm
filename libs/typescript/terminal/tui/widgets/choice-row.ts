import type { OpenTui } from '@effect/ui-opentui';
import type { ColorScheme } from '@rasm/color/theme/scheme';
import type { TuiTheme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const choiceRow = <Msg>(
    h: OpenTui.H<Msg>,
    theme: TuiTheme,
    { choices, highlighted, focused }: { readonly choices: readonly { readonly label: string; readonly message: Msg; readonly tone?: (typeof ColorScheme.Tone)['Type'] | undefined; readonly disabled?: boolean | undefined }[]; readonly highlighted: number; readonly focused: boolean },
) =>
    h.box.style(theme.stack('row', 'item')).children(
        choices.map(({ label, message, tone, disabled = false }, index) => {
            const { box, text } = theme.row({ highlighted: index === highlighted, focused });
            const { fg } = theme.text(disabled ? 'disabled' : `${tone ?? 'neutral'}-text`);
            return h.box
                .key(label)
                .style({ ...box, ...theme.inset('inset'), flexShrink: 0 })
                .on('mousedown', () => (disabled ? undefined : message))
                .children(h.text.style({ ...text, fg }).children(label));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { choiceRow };
