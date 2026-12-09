import type { ExtendScriptHost } from '@rasm/extendscript/host.es5';

// --- [OPERATIONS] ----------------------------------------------------------------------

const suppressAlerts = <A>({ app, UserInteractionLevel }: { readonly app: object; readonly UserInteractionLevel: { readonly DONTDISPLAYALERTS: unknown } }, body: () => A, host: typeof ExtendScriptHost): A => host.preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }, body);
const AlertSuppression = { around: String(suppressAlerts) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AlertSuppression };
