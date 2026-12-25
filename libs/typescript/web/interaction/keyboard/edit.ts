import type { Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const lastKeyDelay = 50;

// --- [TYPES] ---------------------------------------------------------------------------

const Event = UiSchema.TaggedEnum({ Committed: {}, Reverted: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const commits = ({ key, ctrlKey, metaKey, target }: KeyboardEvent) => {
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
                        keydown: (composed, event) => {
                            const { isComposing, repeat, defaultPrevented, timeStamp, key } = event;
                            const ours = !(isComposing || repeat || defaultPrevented) && timeStamp - composed > lastKeyDelay;
                            const reverted = key === 'Escape' ? [Event.Reverted()] : [];
                            return ours ? { state: composed, emit: commits(event) ? [Event.Committed()] : reverted } : undefined;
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
