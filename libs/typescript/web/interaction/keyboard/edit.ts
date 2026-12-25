import type { Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { isCompositionKey } from '#/keyboard/composition';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const Event = UiSchema.TaggedEnum({ Committed: {}, Reverted: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCommitKey = ({ key, ctrlKey, metaKey, target }: KeyboardEvent) => {
    const field = key === 'Enter' && target instanceof HTMLElement ? target : undefined;
    return field?.matches('input:not([type=button], [type=image], [type=reset], [type=submit])') === true || (field?.matches(':read-write') === true && (ctrlKey || metaKey));
};

const stream = (node: HTMLElement): Stream.Stream<typeof Event.Type> =>
    track<undefined, number, typeof Event.Type>(
        {
            initial: -Infinity,
            listeners: [
                [
                    node,
                    {
                        compositionend: (_, { timeStamp }) => ({ state: timeStamp }),
                        keydown: (ended, event) => {
                            const { repeat, defaultPrevented, key } = event;
                            const isHandled = !(repeat || defaultPrevented || isCompositionKey(event, ended));
                            const reverted = key === 'Escape' ? [Event.Reverted()] : [];
                            return isHandled ? { state: ended, emit: isCommitKey(event) ? [Event.Committed()] : reverted } : undefined;
                        },
                    },
                ],
            ],
        },
        undefined,
    );

const EditKeys = Object.assign(Mount.makeStream('EditKeys', {}, stream), { Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditKeys };
