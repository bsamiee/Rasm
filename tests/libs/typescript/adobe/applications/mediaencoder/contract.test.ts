import { MediaEncoder } from '@rasm/mediaencoder/application';
import { mediaEncoderContract } from '@rasm/testing-adobe/contracts/media-encoder';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

mediaEncoderContract.onFake(FakeMediaEncoder.layer, { execute: MediaEncoder.execute, state: FakeMediaEncoder.useSync(({ PresetManager }) => ({ format: PresetManager.getFormatNameList()[0] ?? '' })) });
