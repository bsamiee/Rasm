import { AutomationClient } from '@rasm/macos-automation/client';
import { Array, Effect } from 'effect';
import { AutomationToolsError } from '#/errors';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const clipboard = Effect.fnUntraced(function* () {
    const [
        server,
        {
            live: { instance },
        },
    ] = yield* Effect.all([AutomationClient, Target.current]);
    const pasteboard = yield* server.pasteboard({ content: true });
    const refs = yield* server.intern({ instance, locators: [pasteboard.locator] });
    const ref = yield* Effect.fromOption(Array.head(refs), () => AutomationToolsError.of({ _tag: 'NotInterned' }, Tools.clipboard.name));
    return { clipboard: { ...pasteboard, ref }, ...(yield* Target.condition([instance])) };
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { clipboard };
