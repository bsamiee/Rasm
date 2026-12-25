import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Path } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { form: 'with a name binds its exports to that name', name: 'swatches', read: 'swatches.label;' },
    { form: 'without one runs its side effects', name: undefined, read: 'seen;' },
])(
    'an entry bundled $form in an ES3 script',
    Effect.fnUntraced(function* ({ name, read }) {
        const path = yield* Path.Path;
        const folder = yield* temporaryFolder({ 'package.json': '{}', 'ink.ts': "export const ink = ['ready'].map((word) => `${word}`);\n", 'swatches.ts': "import { ink } from './ink.ts';\n(globalThis as Record<string, unknown>)['seen'] = ink[0];\nexport const label = ink[0];\n" });
        assert.strictEqual(runEcmaScript(`var globalThis = this;\n${yield* bundleScript([path.join(folder, 'swatches.ts')], name)}\n${read}`, 3), 'ready');
    }, Effect.provide(layer)),
);
