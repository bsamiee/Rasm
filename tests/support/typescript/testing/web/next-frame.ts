import { Effect } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const request = requestAnimationFrame.bind(globalThis);
const cancel = cancelAnimationFrame.bind(globalThis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextFrame = Effect.callback<void>((resume) => {
    const handle = request(() => resume(Effect.void));
    return Effect.sync(() => cancel(handle));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { nextFrame };
