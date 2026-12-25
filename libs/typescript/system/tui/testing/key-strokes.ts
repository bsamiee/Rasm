import type { KeyLike, Keymap } from '@opentui/keymap';
import { Array, Cause, Effect, Formatter, Option, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const keyStrokes = (keymap: Pick<Keymap<object>, 'parseKeySequence'>, key: KeyLike) =>
    Option.liftThrowable(() => keymap.parseKeySequence(key))().pipe(
        Option.filter(Array.isReadonlyArrayNonEmpty),
        Effect.fromOption(() => new Cause.IllegalArgumentError(`${Formatter.format(key)} parses to no key stroke`)),
        Effect.map(Array.map(Struct.get('stroke'))),
        Effect.orDie,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { keyStrokes };
