import type { ExtendScriptHost } from '@rasm/extendscript/host.es5';

// --- [OPERATIONS] ----------------------------------------------------------------------

const AlertSuppression = {
    around: String(<A>({ app, UserInteractionLevel }: { readonly app: object; readonly UserInteractionLevel: { readonly DONTDISPLAYALERTS: unknown } }, body: () => A, host: typeof ExtendScriptHost): A => host.preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }, body)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AlertSuppression };
