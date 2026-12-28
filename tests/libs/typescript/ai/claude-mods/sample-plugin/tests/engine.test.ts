import type { EngineInterface } from 'claude-code';
import { expect, mock } from 'claude-code/testing';
import { it } from '#/sample-plugin/tests/it';
import { operate } from '#/sample-plugin/tests/operate';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [FIXTURES] ------------------------------------------------------------------------

const SHADE = { name: 'shades', description: 'Names a shade', prompt: 'Name a shade.' };
const denial = (event: string, detail: string) => ({ failure: { _tag: 'Denied', event, detail } });

// --- [CALLS] ---------------------------------------------------------------------------

it('fails a call the engine turns away in each form it says so, with the reason', async ($, on) => {
    const { promise, resolve } = Promise.withResolvers<string>();
    on('session.send', () => ({ isDelivered: false, reason: 'stopped' }));
    on('session.append', { door: 'note' }, () => ({ deny: 'read only' }));
    on('prompt.submit', { origin: { kind: 'plugin' } }, () => ({ drop: 'not now' }));
    on('session.surfaces', () => ({ value: ['terminal'] }));
    on('session.waitUntil', () => ({ value: undefined }));
    on('ui.log', { to: 'transcript' }, (_, { text }) => {
        resolve(text);
        return { value: undefined };
    });
    on('agent.register', (_, { name }) => (name === SHADE.name ? { value: { agent: `sample:${name}` } } : { deny: 'taken' }));
    on('session.messages', () => {
        throw new Error('unreachable');
    });

    expect([
        await operate($, 'Engine.session.send', { text: 'a', to: 'painter' }),
        await operate($, 'Engine.session.append', { message: { type: 'user', content: [{ type: 'text', text: 'a' }] } }),
        await operate($, 'Engine.agent.register', { ...SHADE, name: 'colors' }),
        await operate($, 'Engine.agent.register', SHADE),
        await operate($, 'Engine.session.messages'),
    ]).toStrictEqual([denial('session.send', 'stopped'), denial('session.append', 'read only'), denial('agent.register', 'taken'), { value: 'sample:shades' }, { failure: { _tag: 'Failed', event: 'session.messages' } }]);

    await operate($, 'Prompts.submitLater', 'a');

    expect(await promise).toMatch(/denied.*not now/v);
});

it('takes a label the model asked for answers only where it was offered', async ($, on) => {
    on('model.classify', (_, { options }) => ({ value: options?.model === 'haiku' ? 'warm' : 'WARM' }));
    const classify = (options: { readonly model?: string }) => operate($, 'Engine.model.classify', 'orange', ['cool', 'warm'], options);

    expect([await classify({ model: 'haiku' }), await classify({})]).toStrictEqual([{ value: { _id: 'Option', _tag: 'Some', value: 'warm' } }, { value: { _id: 'Option', _tag: 'None' } }]);
});

it('takes a numeric exit first, recognizes a qualified signal and reports an unknown one in full', async ($, on) => {
    const signal = 'CUSTOM@vendor';
    const exits = [
        { code: 7, signal },
        { code: null, signal: 'INT@vendor' },
    ].values();
    on('env.get', () => ({ value: undefined }));
    on('process.open', () => ({ value: {} }));
    on('process.end', () => ({ value: undefined }));
    on('process.read', () => ({ value: { exit: exits.next().value ?? { code: null, signal } } }));
    on('process.close', () => ({ value: undefined }));
    const run = () => operate($, 'Processes.run', 'paint');

    expect([await run(), await run(), await run()]).toMatchObject([{ failure: { _tag: 'Exited', code: 7 } }, { failure: { _tag: 'Signaled', signal: 'SIGINT' } }, { failure: { _tag: 'InvalidData', method: 'exitStatus', pathOrDescriptor: 'paint', description: `unsupported exit signal ${signal}` } }]);
});

// --- [SESSION] -------------------------------------------------------------------------

it('tells which loops run, from the start of a turn to its end or to a cleared session', async ($, on) => {
    on('turn.start', (_, { turnId }) => ({ turnId }));
    on('turn.complete', (_, { answer }) => ({ text: answer }));
    on('session.end', (_, { sessionId }) => ({ sessionId }));
    const running = () => Array.fromAsync([operate($, 'Engine.turn.isRunning'), operate($, 'Engine.turn.isRunning', 'painter')]);
    await $.turn.start({ turnId: 't1', text: 'name blue' });
    await $.turn.start({ turnId: 't2', text: 'name red', agentId: 'painter' });
    const both = await running();
    await $.turn.complete({ turnId: 't2', answer: 'red', durationMs: 5, isAborted: false, reason: 'answer', agentId: 'painter' });
    const main = await running();
    await $.session.end({ reason: 'clear', sessionId: 's1', resume: { id: 's1' } });

    expect([both, main, await running()]).toStrictEqual([
        [{ value: true }, { value: true }],
        [{ value: true }, { value: false }],
        [{ value: false }, { value: false }],
    ]);
});

const UNSET = { _id: 'Option', _tag: 'None' };
const MEMORIES: readonly { readonly env: Readonly<Record<string, string>>; readonly settings: Readonly<Record<string, unknown>>; readonly isEnabled: boolean; readonly directory: object }[] = [
    { env: { CLAUDE_CODE_SAFE_MODE: '1', CLAUDE_CODE_DISABLE_AUTO_MEMORY: '0' }, settings: { autoMemoryEnabled: true, autoMemoryDirectory: '/memories' }, isEnabled: false, directory: { ...UNSET, _tag: 'Some', value: '/memories' } },
    { env: { CLAUDE_CODE_DISABLE_AUTO_MEMORY: '1' }, settings: { autoMemoryEnabled: true }, isEnabled: false, directory: UNSET },
    { env: { CLAUDE_CODE_DISABLE_AUTO_MEMORY: '0' }, settings: { autoMemoryEnabled: false, autoMemoryDirectory: 42 }, isEnabled: true, directory: UNSET },
    { env: {}, settings: { autoMemoryEnabled: false }, isEnabled: false, directory: UNSET },
    { env: {}, settings: {}, isEnabled: true, directory: UNSET },
];

it('reads auto memory from the environment before the settings', async ($, on) => {
    const outcomes = new Recorder<unknown>();
    on('env.get', (_, { name }) => ({ value: MEMORIES[outcomes.entries.length]?.env[name] }));
    on('settings.read', () => ({ value: { ...MEMORIES[outcomes.entries.length]?.settings } }));
    await Array.fromAsync(MEMORIES, async () => {
        outcomes.add(await operate($, 'Engine.autoMemory'));
    });

    expect(outcomes.entries.map((outcome, row) => [MEMORIES[row]?.env, outcome])).toStrictEqual(MEMORIES.map(({ env, isEnabled, directory }) => [env, { value: { isEnabled, directory } }]));
});

it('prints to the transcript where a surface shows it, else to the debug log', async ($, on) => {
    const destinations = new Recorder<unknown>();
    const surfaces: ArrayIterator<EngineInterface['session']['surfaces']> = [() => Promise.resolve(['terminal'] as const), () => Promise.resolve([]), () => Promise.reject(new Error('unavailable'))].values();
    on('session.surfaces', async () => ({ value: (await surfaces.next().value?.()) ?? [] }));
    on('ui.log', { text: 'cobalt' }, (_, { to }) => {
        destinations.add(to);
        return { value: undefined };
    });
    await operate($, 'Engine.ui.log', 'cobalt');
    await operate($, 'Engine.ui.log', 'cobalt');
    await operate($, 'Engine.ui.log', 'cobalt');

    expect(destinations.entries).toStrictEqual(['transcript', 'debug', 'debug']);
});

it('names detached work to the host, and prints why it failed', async ($, on) => {
    const events = new Recorder<unknown>();
    const { settle } = mock.clock(on);
    on('session.surfaces', () => ({ value: ['terminal'] }));
    on('session.waitUntil', (_, { label }) => {
        events.add({ label });
        return { value: undefined };
    });
    on('ui.log', { to: 'transcript' }, (_, { text }) => {
        events.add({ text });
        return { value: undefined };
    });
    await operate($, 'Work.fail');
    await settle();

    expect(events.entries).toStrictEqual([{ label: 'sync' }, { text: 'sync failed: colors unread' }]);
});
