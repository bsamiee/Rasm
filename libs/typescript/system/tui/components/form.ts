import type { OpenTui } from '@effect/ui-opentui';
import { TextAttributes } from '@opentui/core';
import { Predicate } from 'effect';
import type { Validation } from 'effect/ui';
import type { Theme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Form = {
    field: <Msg>(h: OpenTui.H<Msg>, { label, field, theme, focused, placeholder, onInput }: { readonly label: string; readonly field: Validation.Field<string>; readonly theme: Theme; readonly focused: boolean; readonly placeholder?: string | undefined; readonly onInput: (value: string) => Msg }) => {
        const invalid = Predicate.isTagged(field, 'Invalid');
        return h.box.style({ flexDirection: 'column' }).children(
            h.text.style(theme.text(focused ? 'accent' : 'secondary', TextAttributes.BOLD)).children(label, field.required && h.span.style(theme.text('danger')).children(' *')),
            h.input
                .style({ ...theme.field(), ...(invalid ? { backgroundColor: theme.color('dangerSurface') } : {}) })
                .value(field.value)
                .placeholder(placeholder ?? null)
                .focused(focused)
                .on('input', ({ value }) => onInput(value)),
            invalid && field.errors.map((error) => h.text.key(error).style(theme.text('danger')).children(error)),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Form };
