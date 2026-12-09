import { hydrate } from '@rasm/web-hosting/html/hydrate';
import { Effect, Layer } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Site } from '#/site/page';
import 'virtual:@rasm/web-ui/theme.css';
import '#/site/theme.css';

// --- [COMPOSITION] ---------------------------------------------------------------------

Site.pipe(hydrate, Layer.effectDiscard, Layer.provide(AtomRegistry.layer), Layer.launch, Effect.runFork);
