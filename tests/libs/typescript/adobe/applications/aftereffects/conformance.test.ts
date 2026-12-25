import { AfterEffects } from '@rasm/aftereffects/application';
import { Layer } from 'effect';
import { conformance } from '#/conformance';
import { FakeAfterEffects } from '#/fake-after-effects';

// --- [TESTS] ---------------------------------------------------------------------------

conformance.onDouble(Layer.effect(AfterEffects, AfterEffects.make).pipe(Layer.provideMerge(Layer.effect(FakeAfterEffects, FakeAfterEffects.make))), { execute: AfterEffects.execute, state: FakeAfterEffects.useSync(({ comp }) => ({ composition: comp.id, layer: comp.layers[1].id })) });
