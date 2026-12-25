import { MediaEncoder } from '@rasm/mediaencoder/application';
import { mediaEncoder } from '@rasm/testing-adobe/contracts/media-encoder';
import { Layer } from 'effect';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

mediaEncoder.onDouble(MediaEncoder.layer.pipe(Layer.provideMerge(FakeMediaEncoder.layer)), { execute: MediaEncoder.execute, state: FakeMediaEncoder.useSync(({ PresetManager }) => ({ format: PresetManager.getFormatNameList()[0] ?? '' })) });
