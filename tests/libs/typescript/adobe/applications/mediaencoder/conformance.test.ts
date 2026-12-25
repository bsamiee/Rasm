import { MediaEncoder } from '@rasm/mediaencoder/application';
import { Layer } from 'effect';
import { conformance } from '#/conformance';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

conformance.onDouble(Layer.effect(MediaEncoder, MediaEncoder.make).pipe(Layer.provideMerge(Layer.effect(FakeMediaEncoder, FakeMediaEncoder.make))), { execute: MediaEncoder.execute, state: FakeMediaEncoder.useSync(({ PresetManager }) => ({ format: PresetManager.getFormatNameList()[0] ?? '' })) });
