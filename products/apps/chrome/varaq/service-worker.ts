import { Effect, Option, Record } from 'effect';
import type manifest from '#/manifest.json';
import { Message } from '#/message';
import { Session } from '#/session';
import { Tabs } from '#/tabs';
import { Thumbnails } from '#/thumbnails';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = <A, E>(effect: Effect.Effect<A, E>): void => {
    Effect.runFork(Effect.ignoreCause(effect, { log: 'Warn' }));
};

const press = (by: number, held: boolean, tab: chrome.tabs.Tab | undefined): void => {
    if (tab !== undefined) {
        run(Thumbnails.capture(tab));
    }
    run(Session.press(by, held));
};

const survey = (windows: chrome.tabs.QueryInfo) =>
    Effect.map(
        Effect.promise(() => browser.tabs.query({ ...windows, active: true })),
        (tabs) => tabs.forEach((tab) => run(Thumbnails.capture(tab))),
    );

const arrive = (windowId: number): void => {
    run(survey({ windowId }));
    run(Tabs.visit);
};

const assign = Effect.gen(function* () {
    const commands = yield* Effect.promise(() => browser.commands.getAll());
    if (commands.some(({ name = '', shortcut }) => shortcut === '' && Object.hasOwn(DIRECTIONS, name))) {
        yield* Effect.promise(() => browser.tabs.create({ url: 'chrome://extensions/shortcuts' }));
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

browser.commands.onCommand.addListener((command, tab) => {
    const by = Record.get<string, number>(DIRECTIONS, command);
    if (Option.isSome(by)) {
        press(by.value, true, tab);
    }
});

browser.action.onClicked.addListener((tab) => {
    press(DIRECTIONS['cycle-forward'], false, tab);
});

browser.runtime.onMessage.addListener((message: unknown) => {
    if (Message.guards.Released(message)) {
        run(Session.release(message.key));
    }
    if (Message.guards.Ready(message)) {
        run(Session.ready(message.key));
    }
});

browser.tabs.onActivated.addListener(({ windowId }) => {
    arrive(windowId);
});

browser.windows.onFocusChanged.addListener(
    (windowId) => {
        if (windowId !== browser.windows.WINDOW_ID_NONE) {
            arrive(windowId);
        }
    },
    { windowTypes: ['normal'] },
);

browser.tabs.onUpdated.addListener((_tabId, { status, url }, tab) => {
    if (tab.active && (status ?? url) !== undefined) {
        run(Thumbnails.capture(tab));
    }
});

browser.runtime.onExtensionLoaded.addListener(({ reason }) => {
    run(survey({ windowType: 'normal' }));
    if (reason === 'install') {
        run(assign);
    }
});
