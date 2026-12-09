import { UxpHost } from '@rasm/uxp/host';
import { Array, Option, Stream } from 'effect';
import { PremierePro } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const events = Stream.unwrap(
    PremierePro.useSync(({ EventManager, Constants: { ProjectEvent, SequenceEvent } }) =>
        Stream.mergeAll(
            Array.map([ProjectEvent.OPENED, ProjectEvent.ACTIVATED, ProjectEvent.CLOSED, SequenceEvent.ACTIVATED, SequenceEvent.CLOSED], (name) =>
                UxpHost.listen(`global listener of ${String(name)}`, { add: (listener) => EventManager.addGlobalEventListener(name, listener), remove: (listener) => EventManager.removeGlobalEventListener(name, listener) }).pipe(Stream.as({ name: String(name), target: Option.none(), detail: Option.none() })),
            ),
            { concurrency: 'unbounded' },
        ),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { events };
