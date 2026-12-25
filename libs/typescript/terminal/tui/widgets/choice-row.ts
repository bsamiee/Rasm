import type { OpenTui } from '@effect/ui-opentui';
import type { ColorScheme } from '@rasm/color/theme/scheme';
import type { TuiTheme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const choiceRow = <Msg>(
    h: OpenTui.H<Msg>,
    theme: TuiTheme,
    { choices, highlighted, focused, choose }: { readonly choices: readonly { readonly label: string; readonly tone?: (typeof ColorScheme.Tone)['Type'] | undefined }[]; readonly highlighted: number; readonly focused: boolean; readonly choose: (index: number) => Msg },
) =>
    h.box.style(theme.stack('row', 'item')).children(
        choices.map(({ label, tone }, index) => {
            const { box, text } = theme.row({ highlighted: index === highlighted, focused });
            return h.box
                .key(label)
                .style({ ...box, ...theme.inset('inset'), flexShrink: 0 })
                .on('mousedown', () => choose(index))
                .children(h.text.style({ ...text, ...(tone !== undefined && { fg: theme.color(`${tone}-text`) }) }).children(label));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { choiceRow };
