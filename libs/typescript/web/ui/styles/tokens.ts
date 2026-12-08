import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { ColorScheme } from '@rasm/color/scheme';
import { Effect, FileSystem } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    FileSystem.FileSystem.pipe(
        Effect.flatMap((fs) => fs.writeFileString('styles/tokens.css', ColorScheme.default.toCss({ layer: 'tokens' }))),
        Effect.provide(layer),
    ),
);
