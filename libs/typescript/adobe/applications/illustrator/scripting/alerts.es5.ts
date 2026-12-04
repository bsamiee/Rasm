import type { ExtendScriptHost } from '@rasm/extendscript/host';

// --- [TYPES] ---------------------------------------------------------------------------

interface Scripting {
    readonly app: object;
    readonly UserInteractionLevel: { readonly DONTDISPLAYALERTS: unknown };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const suppressAlerts = <A>({ app, UserInteractionLevel }: Scripting, body: () => A, host: typeof ExtendScriptHost): A => host.preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }, body);
const AlertSuppression = { around: String(suppressAlerts) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AlertSuppression };
