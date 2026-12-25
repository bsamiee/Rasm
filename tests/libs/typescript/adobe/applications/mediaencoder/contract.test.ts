import { MediaEncoder } from '@rasm/mediaencoder/application';
import { mediaEncoderContract } from '@rasm/testing-adobe/contracts/media-encoder';
import { Effect } from 'effect';
import { FakeMediaEncoder } from '#/fake-media-encoder';

// --- [TESTS] ---------------------------------------------------------------------------

mediaEncoderContract.onFake(FakeMediaEncoder.layer, { execute: MediaEncoder.execute, state: Effect.succeed({ format: 'H.264', preset: '/presets/H.264.epr', source: '/media/film.mov', output: '/media/film.mp4' }) });
