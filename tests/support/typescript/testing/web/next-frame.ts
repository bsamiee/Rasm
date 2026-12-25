import { Effect } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const request = requestAnimationFrame.bind(globalThis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextFrame = Effect.callback<void>((resume) => {
    request(() => resume(Effect.void));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { nextFrame };
