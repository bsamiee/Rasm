import { track } from '@rasm/web-interaction/track';
import { Schema } from 'effect';
import { Mount } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { InputField } from '#/input/field';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options<Msg, R> extends Omit<InputField<boolean, Msg, R>, 'value' | 'onClear'> {
    readonly value: boolean | 'mixed' | null;
    readonly presentation?: 'checkbox' | 'switch' | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const Indeterminate = Mount.makeStream('InputCheckboxIndeterminate', { args: { indeterminate: Schema.Boolean } }, (node: HTMLInputElement, args, changes) =>
    track<typeof args, null, never>(
        {
            initial: null,
            listeners: [[node, { change: (state) => ({ state }) }]],
            draw: (_state, _before, { indeterminate }) => {
                Object.assign(node, { indeterminate });
            },
        },
        args,
        changes,
    ),
);

const InputCheckbox = <Msg, R = never>(h: Html.H<Msg>, { value, presentation = 'checkbox', onUpdate, onCommit, ...frame }: Options<Msg, R>) =>
    InputField(h, { ...frame, labelElement: 'label', filled: value !== null }, (field) =>
        field
            .control(h.input.attrs({ type: 'checkbox', class: `part-${presentation}`, role: presentation === 'switch' ? 'switch' : undefined }))
            .checked(value === true)
            .on('change', ({ checked }) => (frame.busy === true ? undefined : (onCommit ?? onUpdate)?.(checked)))
            .onMount(Indeterminate({ indeterminate: value === 'mixed' })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputCheckbox };
