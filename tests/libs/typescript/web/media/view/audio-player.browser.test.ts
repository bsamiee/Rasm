import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/audio-player.css';
import { assert, expect, it } from '@effect/vitest';
import { Locale } from '@rasm/intl/locale';
import { attachElement } from '@rasm/testing/web/attach-element';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { MediaAsset } from '@rasm/web-media/asset';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { Ladder } from '@rasm/web-media/ladder';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Duration, Effect, Number, Option, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { WavOutputFormat } from 'mediabunny';
import { page, userEvent } from 'vitest/browser';
import { sampleMedia } from '#/sample-media.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 32, maximum: 32 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/png' }] }), peakCount: 8 } as const;

const Recording = Html.component({ name: 'Recording', props: Schema.Struct({ audio: MediaAsset.cases.audio, src: Schema.String, locale: Locale }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: h.props.locale }, view: ({ lang, dir }) => h.div.attrs({ lang, dir }).children(AudioPlayer(h, { key: 'player', props: { audio: h.props.audio, src: h.props.src, label: 'Site visit' } })) }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([{ language: 'en' }, { language: 'fa' }])(
    'plays on from the place pressed on its waveform, counted from the left in $language',
    Effect.fnUntraced(function* ({ language }) {
        const container = yield* attachElement('main');
        container.style.inlineSize = '400px';
        const file = yield* sampleMedia(new WavOutputFormat());
        const src = yield* Effect.acquireRelease(
            Effect.sync(() => URL.createObjectURL(file)),
            (url) => Effect.sync(() => URL.revokeObjectURL(url)),
        );
        const audio = yield* Effect.flatMap(ingestFile(file, options), ({ asset }) => Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.audio)));
        yield* BrowserHost.mountEffect(Recording, { audio, src, locale: new Intl.Locale(language) }, container, { head: false });
        const track = yield* Effect.fromNullishOr(container.querySelector('audio'));
        const waveform = yield* Effect.fromNullishOr(container.querySelector('svg'));
        const total = Duration.toSeconds(audio.duration);
        const stands = (share: number) => Effect.promise(() => expect.poll(() => Number.round(track.currentTime / total, 2)).toBe(share));
        const { left, top, width, height } = waveform.getBoundingClientRect();
        const at = (share: number) => ({ coords: { x: left + width * share, y: top + height / 2 } });
        yield* Effect.promise(() => userEvent.pointer([{ keys: '[MouseLeft>]', ...at(0.25) }, at(0.5), { keys: '[/MouseLeft]' }]));
        yield* stands(0.5);
        const drawn = yield* pixelsOf(waveform);
        const middle = Math.trunc(drawn.height / 2);

        assert.notDeepEqual(drawn.at(Math.trunc(width * 0.3), middle), drawn.at(Math.trunc(width * 0.7), middle));
        assert.deepStrictEqual(drawn.at(Math.trunc(width * 0.3), middle), drawn.at(Math.trunc(width * 0.45), middle));

        yield* Effect.promise(() => expect.element(page.getByRole('slider')).toHaveFocus());
        yield* Effect.promise(() => userEvent.keyboard('{PageUp}{ArrowRight}'));
        yield* stands(0.61);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
