import { systemError } from '@rasm/process/system-error';
import type { EventName } from 'claude-code';
import { Effect, Formatter, String } from 'effect';
import { call } from '#/host/call';

// --- [OPERATIONS] ----------------------------------------------------------------------

const systemCall = <A>(event: EventName, subject: string, run: (signal: AbortSignal) => PromiseLike<A>) =>
    Effect.mapError(call(event, subject, run), ({ cause }) => {
        const [module, ...method] = String.split(event, '.');
        const description = Error.isError(cause) && cause.message !== '' ? cause.message : Formatter.format(cause);
        return systemError({ module, method: method.join('.'), pathOrDescriptor: subject, description, code: / failed(?: to start)?: (?<code>E[0-9A-Z]+)(?::|$)/v.exec(description)?.groups?.['code'] })(cause);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { systemCall };
