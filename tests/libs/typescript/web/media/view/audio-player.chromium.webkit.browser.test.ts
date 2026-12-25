import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { AudioPlayer } from '@rasm/web-media/view/audio-player';
import { Playback } from '@rasm/web-media/view/playback';
import { Array, Duration, Effect, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { WavOutputFormat } from 'mediabunny';
import { page, userEvent } from 'vitest/browser';
import { sampleMedia } from '#/sample-media.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pressed: { player: Schema.String }, Heard: { player: Schema.String, event: Playback }, Left: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Tour = Html.component({ name: 'Tour', props: Schema.Struct({ src: Schema.String }), model: Schema.Struct({ heard: Schema.Array(Schema.String), active: Schema.Boolean }), message: Message }).make({
    init: () => ({ heard: [], active: true }),
    update: { Pressed: ($, { player }) => $.evolve({}).run(Playback.Play.make({ player }).pipe(Command.asNoop)), Heard: ($, { player, event }) => (Playback.guards.Progressed(event) ? $.model : $.evolve({ heard: Array.append(`${player} ${event._tag}`) })), Left: ($) => $.evolve({ active: false }) },
    view: (h, { heard, active }) =>
        h.div.children(
            ['walk', 'interview'].map((player) =>
                h.section
                    .key(player)
                    .children(
                        AudioPlayer(h, { key: player, props: { id: player, audio: { duration: Duration.seconds(20), peaks: new Uint8Array() }, src: h.props.src, label: player, active }, onEmit: (event) => Message.Heard({ player, event }) }),
                        h.button.on('click', Message.Pressed({ player })).children(`Play the ${player}`),
                    ),
            ),
            h.button.on('click', Message.Left()).children('Leave'),
            h.output(heard.join(', ')),
        ),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'rests a recording as another one starts, or as the page leaves it, and tells the page of both',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        const file = yield* sampleMedia(new WavOutputFormat(), { seconds: 20 });
        const src = yield* Effect.acquireRelease(
            Effect.sync(() => URL.createObjectURL(file)),
            (url) => Effect.sync(() => URL.revokeObjectURL(url)),
        );
        yield* BrowserHost.mountEffect(Tour, { src }, container, { head: false });
        const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));
        const hears = (text: string) => Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent(text));
        yield* press('Play the walk');
        yield* hears('walk Played');
        yield* press('Play the interview');
        yield* hears('walk Played, interview Played, walk Paused');
        yield* press('Leave');
        yield* hears('walk Played, interview Played, walk Paused, interview Paused');
    }),
);
