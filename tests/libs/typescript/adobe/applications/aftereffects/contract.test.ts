import { AfterEffects } from '@rasm/aftereffects/application';
import { afterEffects } from '@rasm/testing-adobe/contracts/after-effects';
import { Layer } from 'effect';
import { FakeAfterEffects } from '#/fake-after-effects';

// --- [TESTS] ---------------------------------------------------------------------------

afterEffects.onDouble(Layer.effect(AfterEffects, AfterEffects.make).pipe(Layer.provideMerge(Layer.effect(FakeAfterEffects, FakeAfterEffects.make))), { execute: AfterEffects.execute, state: FakeAfterEffects.useSync(({ comp }) => ({ composition: comp.id, layer: comp.layers[1].id })) });
