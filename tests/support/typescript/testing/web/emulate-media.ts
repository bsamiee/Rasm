import type { Page } from '@playwright/test';
import { Effect, Struct } from 'effect';
import { commands } from 'vitest/browser';

// --- [TYPES] ---------------------------------------------------------------------------

type MediaFeatures = NonNullable<Parameters<Page['emulateMedia']>[0]>;

declare module 'vitest/browser' {
    interface BrowserCommands {
        readonly emulateMedia: (features: MediaFeatures) => Promise<void>;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const emulateMedia = (features: MediaFeatures) =>
    Effect.acquireRelease(
        Effect.promise(() => commands.emulateMedia(features)),
        () => Effect.promise(() => commands.emulateMedia(Struct.Record(['colorScheme', 'contrast', 'forcedColors', 'media', 'reducedMotion'], null))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { emulateMedia };
