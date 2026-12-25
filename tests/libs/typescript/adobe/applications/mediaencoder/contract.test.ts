import { MediaEncoder } from '@rasm/mediaencoder/application';
import { mediaEncoder } from '@rasm/testing-adobe/contracts/media-encoder';
import { Layer } from 'effect';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

mediaEncoder.onDouble(Layer.effect(MediaEncoder, MediaEncoder.make).pipe(Layer.provideMerge(Layer.effect(FakeMediaEncoder, FakeMediaEncoder.make))), { execute: MediaEncoder.execute, state: FakeMediaEncoder.useSync(({ PresetManager }) => ({ format: PresetManager.getFormatNameList()[0] ?? '' })) });
