import { Ui } from '@rasm/claude-mods/session/ui';
import type { On, PromptPainted, RenderSurface, ToolCallResult } from 'claude-code';
import { type Engine, expect, mock, type Mounted, type Plugin } from 'claude-code/testing';
import { Arbitrary, Effect, Equal, Schema } from 'effect';
import { it } from '#/sample-plugin/tests/it';
import { operate } from '#/sample-plugin/tests/operate';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [FIXTURES] ------------------------------------------------------------------------

const NONE = { _id: 'Option', _tag: 'None' };
const some = <A>(value: A) => ({ _id: 'Option', _tag: 'Some', value });
const SCROLL = { offset: 0, bodyRows: 10 };
const band = (surface: RenderSurface, hasSurvey: boolean) => ({ plugin: 'sample', surface, component: 'AbovePrompt', requestId: `band-${surface}`, props: { hasSurvey, isCollapsed: false, isWorking: false, maxRows: 10, bodyColumns: 80, scroll: SCROLL, view: {} } }) as const;
const pane = (surface: RenderSurface, requestId: 'broken' | 'inspector') => ({ plugin: 'sample', surface, component: 'Pane', requestId, props: { title: 'Inspector', isFocused: false, bodyColumns: 40, placement: 'dock', scroll: SCROLL, view: {} } }) as const;

// --- [QUESTIONS] -----------------------------------------------------------------------

const reply = (answers: Readonly<Record<string, string>>, annotation: object = {}): ToolCallResult => ({ result: { answers, annotations: { 'Palette?': annotation } } });
const picked = (labels: readonly string[], other: object, notes: object) => ({ value: { _tag: 'Picked', labels, other, notes } });
const REPLIES: readonly { readonly holds: string; readonly multiSelect: boolean; readonly result: ToolCallResult; readonly outcome: object }[] = [
    { holds: 'a label with a comma', multiSelect: false, result: reply({ 'Palette?': 'Blue, green' }), outcome: picked(['Blue, green'], NONE, NONE) },
    { holds: 'quoted labels, a typed answer and notes', multiSelect: true, result: reply({ 'Palette?': '"Blue, green", Red, "teal, dark"' }, { notes: 'saturated' }), outcome: picked(['Blue, green', 'Red'], some('teal, dark'), some('saturated')) },
    { holds: 'a typed answer alone', multiSelect: true, result: reply({ 'Palette?': '"teal, dark"' }, { notes: '' }), outcome: { value: { _tag: 'Other', text: 'teal, dark', notes: NONE } } },
    { holds: 'notes alone', multiSelect: true, result: reply({ 'Palette?': '' }, { notes: 'not sure' }), outcome: { value: { _tag: 'Noted', notes: 'not sure' } } },
    { holds: 'nothing', multiSelect: true, result: reply({ 'Palette?': '' }, { notes: '' }), outcome: { value: { _tag: 'Declined' } } },
    { holds: 'a question left unanswered', multiSelect: false, result: reply({}, { unanswered: 'skipped' }), outcome: { value: { _tag: 'Declined' } } },
    { holds: 'a denial', multiSelect: false, result: { deny: 'dismissed' }, outcome: { value: { _tag: 'Declined' } } },
    { holds: 'no answer to the question', multiSelect: false, result: reply({}), outcome: { failure: { _tag: 'InvalidReply', detail: 'no answer' } } },
    { holds: 'an error', multiSelect: false, result: { isError: true, text: 'no surface', result: {} }, outcome: { failure: { _tag: 'InvalidReply', detail: 'no surface' } } },
];

it('reads each form of reply to a question', async ($, on) => {
    const results = REPLIES.values();
    on('session.surfaces', () => ({ value: ['terminal'] }));
    on('agent.call', () => ({ value: results.next().value?.result ?? { deny: 'no reply' } }));
    const outcomes = await Array.fromAsync(REPLIES, async ({ holds, multiSelect }) => ({ holds, ...(await operate($, 'Ui.ask', { question: 'Palette?', header: 'Palette', multiSelect, options: [{ label: 'Blue, green' }, { label: 'Red' }] })) }));

    expect(outcomes).toStrictEqual(REPLIES.map(({ holds, outcome }) => ({ holds, ...outcome })));
});

// --- [THEMES] --------------------------------------------------------------------------

const painter: Plugin = {
    name: 'painter',
    register(on) {
        on('command.run', { command: 'repaint' }, async ($) => {
            await $.theme.set({ backdrop: { scene: 'theirs' } });
            return { text: '' };
        });
    },
};
const recordScenes = (on: On) => {
    const scenes = new Recorder<string | undefined>();
    on('theme.set', (_, { backdrop }) => {
        scenes.add(backdrop?.scene);
        return { value: { isDrawn: true, requestId: 'theme' } };
    });
    on('theme.clear', () => {
        scenes.add('cleared');
        return { value: { isDrawn: false, reason: 'cleared' } };
    });
    return scenes;
};

it('restores the theme under each preview as it closes, down to the one set before them or none', async ($, on) => {
    const scenes = recordScenes(on);
    await operate($, 'Themes.nested');

    expect(scenes.take()).toStrictEqual(['outer', 'inner', 'outer', 'cleared']);

    await operate($, 'Ui.theme.set', { backdrop: { scene: 'base' } });
    await operate($, 'Themes.nested');

    expect(scenes.entries).toStrictEqual(['base', 'outer', 'inner', 'outer', 'base']);
});

it('leaves the top preview shown as one under it closes, then skips the closed one', async ($, on) => {
    const scenes = recordScenes(on);
    await operate($, 'Themes.crossed');

    expect(scenes.entries).toStrictEqual(['outer', 'inner', 'cleared']);
});

it(
    'leaves a theme another plugin set over a preview, and refuses to preview over its backdrop',
    async ($, on) => {
        const scenes = recordScenes(on);
        on('session.version', async () => {
            await $.command.run({ command: 'repaint', args: '', origin: { kind: 'composer' }, presentation: { isFullscreen: false, columns: 80 } });
            return { value: { version: '1.0.0' } };
        });

        expect(await operate($, 'Themes.during')).toStrictEqual({ value: { version: '1.0.0' } });
        expect(await operate($, 'Themes.during')).toStrictEqual({ failure: { _tag: 'Conflict', owner: 'painter' } });
        expect(scenes.entries).toStrictEqual(['ours', 'theirs']);
    },
    { plugins: [painter] },
);

// --- [DRAFTS] --------------------------------------------------------------------------

const DRAFTS: readonly { readonly draft: string; readonly answer: (text: string, tries: number) => PromptPainted; readonly tries: readonly string[]; readonly painted: object }[] = [
    { draft: 'edited while it was painted', answer: (text) => ({ text: 'orange', cursor: 6, isPainted: text === 'orange' }), tries: ['red', 'orange'], painted: { text: 'orange', isPainted: true } },
    { draft: 'shown but not painted', answer: (text) => ({ text, cursor: 3, isPainted: false }), tries: ['red'], painted: { text: 'red', isPainted: false } },
    { draft: 'edited at every try', answer: (_, tries) => ({ text: `edit ${tries}`, cursor: 0, isPainted: false }), tries: ['red', 'edit 1', 'edit 2', 'edit 3', 'edit 4', 'edit 5', 'edit 6', 'edit 7', 'edit 8'], painted: { text: 'edit 9', isPainted: false } },
];

it('paints a draft over the text it holds, in a bounded number of tries', async ($, on) => {
    const paints = new Recorder<unknown>();
    const done = new Recorder<string>();
    on('prompt.read', () => ({ value: { text: 'red', cursor: 3 } }));
    on('prompt.paint', (_, e) => {
        paints.add(e);
        return { value: DRAFTS[done.entries.length]?.answer(e.text ?? '', paints.entries.length) ?? { text: '', cursor: 0, isPainted: false } };
    });
    const outcomes = await Array.fromAsync(DRAFTS, async ({ draft }) => {
        const outcome = await operate($, 'Views.embolden');
        done.add(draft);
        return { draft, paints: paints.take(), ...outcome };
    });

    expect(outcomes).toMatchObject(DRAFTS.map(({ draft, tries, painted }) => ({ draft, paints: tries.map((text) => ({ text, decorations: [{ start: 0, end: text.length, bold: true }] })), value: painted })));
});

// --- [BAND] ----------------------------------------------------------------------------

const recordNotices = (on: On) => {
    const notices = new Recorder<unknown>();
    on('ui.notify', (_, { text, key }) => {
        notices.add({ text, key });
        return { value: { isSent: true, channel: 'client' } };
    });
    on('ui.cancelNotify', (_, { key }) => {
        notices.add({ canceled: key });
        return { value: { isSent: true } };
    });
    return notices;
};

it('notifies of rows a band gains and cancels rows it loses, on unload too', async ($, on) => {
    const notices = recordNotices(on);
    on('session.end', (_, { sessionId }) => ({ sessionId }));
    const after = async (rows: Schema.Json) => {
        await operate($, 'Views.band', rows);
        return notices.take();
    };

    expect(await after({ red: 'Red', blue: 'Blue' })).toStrictEqual([
        { text: 'Red', key: 'red' },
        { text: 'Blue', key: 'blue' },
    ]);
    expect(await after({ red: 'Ruby', blue: 'Blue' })).toStrictEqual([]);
    expect(await after({ red: 'Ruby', green: 'Green' })).toStrictEqual([{ text: 'Green', key: 'green' }, { canceled: 'blue' }]);

    await $.session.end({ reason: 'unload', sessionId: 's', resume: { id: 's' } });

    expect(notices.entries).toStrictEqual([{ canceled: 'red' }, { canceled: 'green' }]);
});

it('draws a band of buttons that run their row, and leaves the place to a survey or an empty band', async ($, on) => {
    recordNotices(on);
    const { settle } = mock.clock(on);
    await operate($, 'Views.band', { red: 'Red', blue: 'Blue' });
    await settle();
    const [bandPane, surveyPane] = await Promise.all([$.ui.mount(band('terminal', false)), $.ui.mount(band('desktop', true))]);
    const buttons = await bandPane.findAll({ type: 'Button' });

    expect(buttons.map(({ key, text }) => [key, text])).toStrictEqual([
        ['red', 'Red'],
        ['blue', 'Blue'],
    ]);
    expect(await surveyPane.findAll({ type: 'Button' })).toStrictEqual([]);

    await bandPane.press({ key: 'blue' });

    expect(await operate($, 'Label.read')).toStrictEqual({ value: 'pressed Blue' });

    await operate($, 'Views.band', {});

    expect(await bandPane.findAll({ type: 'Button' })).toStrictEqual([]);
});

// --- [PANES] ---------------------------------------------------------------------------

const mountInspector = async ($: Engine, surface: RenderSurface, settle: () => Promise<void>): Promise<Mounted<RenderSurface, 'Pane'>> => {
    const mounted = await $.ui.mount(pane(surface, 'inspector'));
    const button = await mounted.find({ key: 'mark' });
    await (button === undefined ? mounted.unmount().then(settle) : undefined);
    return button === undefined ? mountInspector($, surface, settle) : mounted;
};

it("draws a pane from the mod's state on every surface, redrawn as a handler changes it", async ($, on) => {
    const { settle } = mock.clock(on);
    const outcomes = await Array.fromAsync(['terminal', 'desktop', 'vscode', 'mobile'] as const, async (surface) => {
        await operate($, 'Label.write', 'blank');
        const mounted = await mountInspector($, surface, settle);
        const label = () => mounted.find({ type: 'Text' });
        const first = await label();
        await mounted.press({ key: 'mark' });
        const pressed = await label();
        await mounted.input({ key: 'name', text: 'cobalt' });
        const submitted = await label();
        const rasters = await mounted.findAll({ type: 'Raster' });
        await mounted.unmount();
        return { surface, labels: [first?.text, pressed?.text, submitted?.text], rasters: rasters.length };
    });
    const labels = ['blank', 'marked', 'cobalt'];

    expect(outcomes).toStrictEqual([
        { surface: 'terminal', labels, rasters: 1 },
        { surface: 'desktop', labels, rasters: 0 },
        { surface: 'vscode', labels, rasters: 0 },
        { surface: 'mobile', labels, rasters: 0 },
    ]);
});

it('draws the engine in place of a row that fails, and logs a failed row or handler with its place', async ($, on) => {
    const lines = new Recorder<string>();
    on('ui.log', (_, { text }) => {
        lines.add(text);
        return { value: undefined };
    });
    const { settle } = mock.clock(on);
    await operate($, 'Label.read');
    const inspector = await mountInspector($, 'terminal', settle);
    const broken = await $.ui.mount(pane('terminal', 'broken'));
    await inspector.press({ key: 'break' });

    expect(await broken.findAll({ type: 'Text' })).toStrictEqual([]);
    expect(lines.entries.filter((line) => /handler failed|render failed/v.test(line))).toStrictEqual([expect.stringMatching(/component render failed.*component=Pane.*request=broken/sv), expect.stringMatching(/element handler failed.*element=break.*component=Pane.*requestId=inspector.*surface=terminal/sv)]);
});

it('closes a pane only where its mod allows it, leaving a pane that is not open to the host', async ($, on) => {
    const closed = new Recorder<string>();
    const open = [['inspector'], [], ['inspector']].values();
    on('ui.panes', () => ({ value: (open.next().value ?? []).map((id) => ({ id, title: 'Inspector', isShown: true, isFocused: false, isPlaced: true })) }));
    on('ui.close', (_, { id }) => {
        closed.add(id);
        return { value: undefined };
    });
    const close = async (label: string) => {
        await operate($, 'Label.write', label);
        await operate($, 'Engine.ui.close', { id: 'inspector' });
        return closed.take();
    };

    expect([await close('unsaved'), await close('unsaved'), await close('saved')]).toStrictEqual([[], ['inspector'], ['inspector']]);
});

it('scrolls a pane it opens only once the pane is drawn, and opens none the mod does not declare', async ($, on) => {
    const { settle } = mock.clock(on);
    const events = new Recorder<unknown>();
    on('ui.panes', () => ({ value: [] }));
    on('ui.open', (_, e) => {
        events.add(e);
        return { value: { isPlaced: true } };
    });
    const opening = operate($, 'Ui.openPane', { id: 'inspector', title: 'Row 9' }, { to: { key: 'mark' } });
    const early = await Promise.race([opening, settle()]);

    expect(early).toBeUndefined();
    expect(events.entries).toStrictEqual([{ id: 'inspector', title: 'Row 9' }]);

    await $.ui.mount(pane('terminal', 'inspector'));

    expect(await opening).toStrictEqual({ failure: { _tag: 'Failed', event: 'ui.scroll' } });
    expect(await operate($, 'Ui.openPane', { id: 'missing' })).toStrictEqual({ failure: { _tag: 'Unconfigured' } });
});

// --- [PLACED_ROWS] ---------------------------------------------------------------------

const Id = Schema.Literals(['chart', 'table']);
const Step = Schema.TaggedUnion({ Place: { id: Id }, Draw: { id: Id, surface: Schema.Literals(['terminal', 'desktop']), onScreen: Schema.NullOr(Schema.Struct({ first: Schema.Int, last: Schema.Int, of: Schema.Int })) }, Clear: {} });
const steps = Arbitrary.schema(Schema.Array(Step).check(Schema.isMaxLength(12)));
const Sent = Schema.fromJsonString(Schema.Json);
const encodeSent = Schema.encodeSync(Sent);
const decodeSent = Schema.decodeSync(Sent);
type Rows = Readonly<Record<string, { readonly requestId: string; readonly onScreen: Readonly<Record<string, Schema.Json>>; readonly fullscreen: boolean }>>;

it('tells of each row a mod placed where it is drawn since, over any order of placing, drawing and clearing', async ($, on) => {
    const minted = new Recorder<string>();
    on('ui.place', (_, { id }) => {
        const requestId = `${id}-${minted.entries.length}`;
        minted.add(requestId);
        return { value: { isPlaced: true, requestId } };
    });
    on('session.end', (_, { sessionId }) => ({ sessionId }));
    const clear = () => $.session.end({ reason: 'clear', sessionId: 's', resume: { id: 's' } });
    const perform = (rows: Rows) =>
        Step.match({
            Place: async ({ id }): Promise<Rows> => {
                await operate($, 'Ui.place', id);
                return { ...rows, [id]: { requestId: minted.entries.at(-1) ?? '', onScreen: {}, fullscreen: false } };
            },
            Draw: async ({ id, surface, onScreen }): Promise<Rows> => {
                const row = rows[id] ?? { requestId: 'elsewhere', onScreen: {}, fullscreen: false };
                const mounted = await $.ui.mount({ plugin: 'sample', surface, component: 'Placed', requestId: row.requestId, props: { id, plugin: 'sample', onScreen } });
                await mounted.unmount();
                return { ...rows, [id]: { ...row, onScreen: { ...row.onScreen, [surface]: onScreen === null ? NONE : some(onScreen) } } };
            },
            Clear: async (): Promise<Rows> => {
                await clear();
                return {};
            },
        });
    const tellsRows = async (sequence: readonly (typeof Step.Type)[]) => {
        await clear();
        const rows = await sequence.reduce((previous, step) => previous.then((before) => perform(before)(step)), Promise.resolve<Rows>({}));
        return Equal.equals(await operate($, 'Rows.read'), decodeSent(encodeSent({ value: rows })));
    };
    const result = await Arbitrary.checkEffect(steps, (sequence) => Effect.promise(() => tellsRows(sequence)), { runs: 25 }).pipe(Effect.runPromise);

    expect(Arbitrary.formatCheckFailure(result)).toBeUndefined();
});

// --- [RASTERS] -------------------------------------------------------------------------

const grid = [
    [{ glyph: 'A' }, { glyph: 'B', foreground: 0x11_22_33 }, { glyph: 'C', background: 0x44_55_66 }],
    [{ glyph: 'D', foreground: 0x02_08_fe, background: 0xfa_45_07 }, { glyph: '' }, { glyph: '😀', foreground: 0 }],
];
const RASTERS = [
    { size: 'as given', columns: 3, rows: 2, painted: [3, 2, '41000000000000010000000142000000332211000000000143000000000000016655440044000000fe0802000745fa0020000000000000010000000100f601000000000000000001'] },
    { size: 'cut to whole cells', columns: 1.7, rows: 1.4, painted: [1, 1, '410000000000000100000001'] },
    { size: 'less than nothing', columns: -3, rows: 2.9, painted: [0, 2, ''] },
];

it('packs the cells of a raster by row as little-endian glyph, foreground and background words', () => {
    const outcomes = RASTERS.map(({ size, columns, rows }) => {
        const raster = Ui.raster({ key: 'swatch', columns, rows }, (column, row) => grid[row]?.[column] ?? { glyph: '?' });
        return { size, painted: [raster.columns, raster.rows, Uint8Array.fromBase64(raster.cells).toHex()] };
    });

    expect(outcomes).toStrictEqual(RASTERS.map(({ size, painted }) => ({ size, painted })));
});
