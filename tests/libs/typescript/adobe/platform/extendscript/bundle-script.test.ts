import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Path } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { form: 'under a name binds the exports of each entry to it', name: 'swatches', expression: '[swatches.label, swatches.ink].join();', expected: 'ready,ready,1' },
    { form: 'under none runs the side effects of each entry', name: undefined, expression: '[seen, listed].join();', expected: 'ready,ready,1' },
])(
    'a bundle of two entries $form in an ES3 script',
    Effect.fnUntraced(function* ({ name, expression, expected }) {
        const path = yield* Path.Path;
        const folder = yield* temporaryFolder({
            'package.json': '{}',
            'ink.ts': "export const ink = ['ready'].concat(`${1}`);\n(globalThis as Record<string, unknown>)['listed'] = ink;\n",
            'swatches.ts': "import { ink } from './ink.ts';\n(globalThis as Record<string, unknown>)['seen'] = ink[0];\nexport const label = ink[0];\n",
        });
        assert.strictEqual(runEcmaScript(`var globalThis = this;\n${yield* bundleScript([path.join(folder, 'swatches.ts'), path.join(folder, 'ink.ts')], name)}\n${expression}`, 3), expected);
    }, Effect.provide(layer)),
);
