import type { EngineInterface } from 'claude-code';
import { expect, mock } from 'claude-code/testing';
import { evaluate } from '#/sample-plugin/tests/evaluate';
import { it } from '#/sample-plugin/tests/it';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [TESTS] ---------------------------------------------------------------------------

it('sends a message to the session or an agent without waiting for its turn, and notes one in either', async ($, on) => {
    const sent = new Recorder<unknown>();
    on('prompt.submit', (_, { text, wait }) => {
        sent.add({ text, wait });
        return { text };
    });
    on('session.send', (_, { text, to }) => {
        sent.add({ text, to });
        return { isDelivered: true };
    });
    const { appended } = mock.session(on);
    await $.turn.complete({ turnId: 'reviewed', answer: 'review the draft', durationMs: 5, isAborted: false, reason: 'answer' });
    await evaluate($, 'Engine.send', 'review the tint', 'painter');
    await evaluate($, 'Engine.append', 'the draft moved');
    await evaluate($, 'Engine.append', 'the tint moved', 'painter');

    expect(sent.entries).toStrictEqual([
        { text: 'review the draft', wait: false },
        { text: 'review the tint', to: 'painter' },
    ]);
    expect(appended().map(({ agentId, message }) => [agentId, message.content])).toStrictEqual([
        [undefined, [{ type: 'text', text: 'the draft moved' }]],
        ['painter', [{ type: 'text', text: 'the tint moved' }]],
    ]);
});

it('fails a message or a read the host turns away, with its reason', async ($, on) => {
    on('session.send', () => ({ isDelivered: false, reason: 'stopped' }));
    on('session.append', { door: 'note' }, () => ({ deny: 'read only' }));
    on('session.messages', () => ({ deny: 'private' }));

    expect([await evaluate($, 'Engine.send', 'a', 'painter'), await evaluate($, 'Engine.append', 'a'), await evaluate($, 'Engine.messages')]).toStrictEqual([
        { failure: { _tag: 'Refused', event: 'session.send', detail: 'stopped' } },
        { failure: { _tag: 'Refused', event: 'session.append', detail: 'read only' } },
        { failure: { _tag: 'Refused', event: 'session.messages', detail: 'private' } },
    ]);
});

it('asks the host for the messages of one agent, range or saved session alone', async ($, on) => {
    const asked = new Recorder<unknown>();
    on('session.messages', (_, e) => {
        asked.add(e);
        return { value: [] };
    });
    await evaluate($, 'Engine.messages');
    await evaluate($, 'Engine.messages', { agentId: 'painter', last: 5 });
    await evaluate($, 'Engine.messages', { after: 'row-9' });
    await evaluate($, 'Engine.savedMessages', 's1');

    expect(asked.entries).toStrictEqual([{}, { agentId: 'painter', last: 5 }, { after: 'row-9' }, { id: 's1' }]);
});

it('tells which loops run, from the start of a turn to its end or to a cleared session', async ($, on) => {
    on('turn.start', (_, { turnId }) => ({ turnId }));
    on('turn.complete', (_, { answer }) => ({ text: answer }));
    on('session.end', (_, { sessionId }) => ({ sessionId }));
    const running = () => Array.fromAsync([evaluate($, 'Engine.isRunning'), evaluate($, 'Engine.isRunning', 'painter')]);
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

it('registers an agent while it runs under the type the host answers, or fails with its reason', async ($, on) => {
    on('agent.register', (_, { name }) => (name === 'shades' ? { value: { agent: `sample:${name}` } } : { deny: 'taken' }));

    expect([await evaluate($, 'Engine.register', 'shades'), await evaluate($, 'Engine.register', 'colors')]).toStrictEqual([{ value: 'sample:shades' }, { failure: { _tag: 'Refused', event: 'agent.register', detail: 'taken' } }]);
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
    const read = new Recorder<unknown>();
    on('env.get', (_, { name }) => ({ value: MEMORIES[read.entries.length]?.env[name] }));
    on('settings.read', () => ({ value: { ...MEMORIES[read.entries.length]?.settings } }));
    await Array.fromAsync(MEMORIES, async () => {
        read.add(await evaluate($, 'Engine.autoMemory'));
    });

    expect(read.entries.map((outcome, row) => [MEMORIES[row]?.env, outcome])).toStrictEqual(MEMORIES.map(({ env, isEnabled, directory }) => [env, { value: { isEnabled, directory } }]));
});

it('prints to the transcript where a surface shows it, else to the debug log', async ($, on) => {
    const printed = new Recorder<unknown>();
    const surfaces: ArrayIterator<EngineInterface['session']['surfaces']> = [() => Promise.resolve(['terminal'] as const), () => Promise.resolve([]), () => Promise.reject(new Error('unavailable'))].values();
    on('session.surfaces', async () => ({ value: (await surfaces.next().value?.()) ?? [] }));
    on('ui.log', { text: 'cobalt' }, (_, { to }) => {
        printed.add(to);
        return { value: undefined };
    });
    await evaluate($, 'Engine.log', 'cobalt');
    await evaluate($, 'Engine.log', 'cobalt');
    await evaluate($, 'Engine.log', 'cobalt');

    expect(printed.entries).toStrictEqual(['transcript', 'debug', 'debug']);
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
    await evaluate($, 'Work.fail');
    await settle();

    expect(events.entries).toStrictEqual([{ label: 'sync' }, { text: 'sync failed: colors unread' }]);
});

it('takes a label the model asked for answers only where it was offered', async ($, on) => {
    on('model.classify', (_, { options }) => ({ value: options?.model === 'haiku' ? 'warm' : 'WARM' }));
    const classify = (options: { readonly model?: string }) => evaluate($, 'Engine.classify', 'orange', ['cool', 'warm'], options);

    expect([await classify({ model: 'haiku' }), await classify({})]).toStrictEqual([{ value: { _id: 'Option', _tag: 'Some', value: 'warm' } }, { value: UNSET }]);
});
