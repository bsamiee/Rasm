import { Console, Effect } from 'effect';

Effect.runPromise(Effect.fail(new Error('missing')));
const failure = new Error('local');
export const missing = Effect.fail(failure);
export const emit = Effect.forEach(['a'], Console.log);
