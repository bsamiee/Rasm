import { hydrate } from '@rasm/web-hosting/html/hydrate';
import { Effect, Layer } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Site } from '#/site/site';
import '#/site/theme.css';

// --- [COMPOSITION] ---------------------------------------------------------------------

hydrate(Site).pipe(Layer.provide(AtomRegistry.layer), Layer.launch, Effect.runFork);
