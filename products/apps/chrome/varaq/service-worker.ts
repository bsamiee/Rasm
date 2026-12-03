import { Effect, Function, Layer, ManagedRuntime, Match, Option, Record, Schema } from 'effect';
import { SwitchError } from '#/error';
import { Ready, Released } from '#/messages';
import { Recency } from '#/tabs/recency';
import { DIRECTIONS, Switching } from '#/tabs/session';
import { capture } from '#/thumbnails/capture';
import { Thumbnails } from '#/thumbnails/store';

// --- [OPERATIONS] ----------------------------------------------------------------------

const received = Schema.decodeUnknownOption(Schema.Union([Released, Ready]));

const unassigned = Effect.tryPromise({ try: () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' }), catch: SwitchError.of({ _tag: 'Gone' }, 'shortcuts page') }).pipe(
    Effect.when(
        Effect.map(Effect.tryPromise({ try: () => browser.commands.getAll(), catch: SwitchError.of({ _tag: 'Gone' }, 'commands') }), (commands) => commands.some(({ name = '', shortcut = '' }) => shortcut === '' && Object.hasOwn(DIRECTIONS, name))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [RUNTIME]

const runtime = ManagedRuntime.make(Switching.layer.pipe(Layer.provideMerge(Layer.merge(Recency.layer, Thumbnails.layer))));

const run = <A, E>(effect: Effect.Effect<A, E, ManagedRuntime.ManagedRuntime.Services<typeof runtime>>): void => {
    runtime.runFork(effect.pipe(Effect.tapCause(Effect.logWarning), Effect.ignore));
};

// --- [PRESSES]

const pressed = (by: number, held: boolean, tab: Option.Option<chrome.tabs.Tab>): void => {
    run(Effect.transposeOption(Option.map(tab, ({ windowId }) => capture(windowId))));
    run(Switching.use(({ command }) => command(by, held, tab)));
};

browser.commands.onCommand.addListener((command, tab) => {
    Option.match(Record.get<string, number>(DIRECTIONS, command), { onNone: Function.constVoid, onSome: (by) => pressed(by, true, Option.fromUndefinedOr(tab)) });
});

browser.action.onClicked.addListener((tab) => {
    pressed(DIRECTIONS['cycle-forward'], false, Option.some(tab));
});

// --- [MESSAGES]

browser.runtime.onMessage.addListener((message, _sender, respond) =>
    Option.match(received(message), {
        onNone: () => false,
        onSome: (sent) =>
            Match.valueTags(sent, {
                Released: ({ key }) => {
                    run(Switching.use(({ released }) => released(key)));
                    return false;
                },
                Ready: ({ key }) => {
                    run(Effect.map(Switching.use(({ ready }) => ready(key)), (opened) => respond(Option.getOrUndefined(opened))));
                    return true;
                },
            }),
    }),
);

// --- [TABS]

const arrived = (windowId: number): void => {
    run(Recency.use(({ visited }) => visited));
    run(capture(windowId));
};

browser.tabs.onActivated.addListener(({ windowId }) => {
    arrived(windowId);
});

browser.windows.onFocusChanged.addListener(
    (windowId) => {
        if (windowId !== browser.windows.WINDOW_ID_NONE) {
            arrived(windowId);
        }
    },
    { windowTypes: ['normal'] },
);

browser.tabs.onUpdated.addListener((_tabId, { status }, tab) => {
    if (status === 'complete' && tab.active) {
        run(capture(tab.windowId));
    }
});

browser.tabs.onRemoved.addListener((tabId) => {
    run(Thumbnails.use(({ drop }) => drop(tabId)));
    run(Recency.use(({ left }) => left(tabId)));
});

browser.tabs.onReplaced.addListener((added, removed) => {
    run(Thumbnails.use(({ move }) => move(removed, added)));
    run(Recency.use(({ moved }) => moved(removed, added)));
});

// --- [LOADS]

browser.runtime.onExtensionLoaded.addListener(({ reason }) => {
    run(
        Effect.gen(function* () {
            const open = yield* Effect.tryPromise({ try: () => browser.tabs.query({ windowType: 'normal' }), catch: SwitchError.of({ _tag: 'Gone' }, 'tabs') });
            yield* Thumbnails.use(({ relink }) => relink(open));
            yield* Effect.validate(
                open.filter(({ active }) => active),
                ({ windowId }) => capture(windowId),
                { concurrency: 'unbounded', discard: true },
            );
        }),
    );
    if (reason === 'install') {
        run(unassigned);
    }
});
