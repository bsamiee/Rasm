import { AfterEffects } from '@rasm/aftereffects/application';
import { afterEffectsContract } from '@rasm/testing-adobe/contracts/after-effects';
import { FakeAfterEffects } from '#/fake-after-effects';

// --- [TESTS] ---------------------------------------------------------------------------

afterEffectsContract.onFake(FakeAfterEffects.layer, { execute: AfterEffects.execute, state: FakeAfterEffects.useSync(({ comp }) => ({ composition: comp.id, layer: comp.layers[1].id })) });
