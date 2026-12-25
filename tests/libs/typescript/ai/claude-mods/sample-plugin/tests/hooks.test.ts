import type { Args, Chunk, On, TurnStepResult } from 'claude-code';
import { type Engine, expect, mock, type Plugin } from 'claude-code/testing';
import { Array } from 'effect';
import { it } from '#/sample-plugin/tests/it';
import { operate } from '#/sample-plugin/tests/operate';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [OPERATIONS] ----------------------------------------------------------------------

const countLogs = (on: On) => {
    const lines = new Recorder<string>();
    on('ui.log', (_, { text }) => {
        lines.add(text);
        return { value: undefined };
    });
    return (part: string) => Array.countBy(lines.entries, (line) => line.includes(part));
};
const submit = ($: Engine, text: string) => $.prompt.submit({ text, wait: true, origin: { kind: 'composer' } });

// --- [LIFETIME] ------------------------------------------------------------------------

it('builds its layer at the first event, once for events at the same time, and keeps it until the mod unloads', async ($, on) => {
    const logged = countLogs(on);
    on('session.end', (_, { sessionId }) => ({ sessionId }));
    const end = (reason: Args<'session.end'>['reason']) => $.session.end({ reason, sessionId: 's', resume: { id: 's' } });
    await Promise.all([operate($, 'Label.write', 'red'), operate($, 'Label.read')]);
    await end('clear');
    await end('resume');

    expect([logged('layer opened'), logged('layer closed'), await operate($, 'Label.read')]).toStrictEqual([1, 0, { value: 'red' }]);

    await end('unload');

    expect([logged('layer opened'), logged('layer closed')]).toStrictEqual([1, 1]);
});

it('starts again at the next event after its layer failed, and says why to a person whose command met the failure', async ($, on) => {
    const environments = [{ SAMPLE_REFUSAL: 'layer' }, { SAMPLE_REFUSAL: 'dye' }].values();
    on('process.hookEnv', () => ({ value: environments.next().value ?? {} }));
    on('prompt.submit', (_, { text }) => ({ text }));

    expect(await submit($, 'red')).toStrictEqual({ text: 'red' });
    expect(await $.command.run({ command: 'evaluate', args: '', origin: { kind: 'composer' }, presentation: { isFullscreen: false, columns: 80 } })).toMatchObject({ text: expect.stringContaining('dye broke'), isTextDisplayOnly: true });
    expect(await submit($, 'red')).toStrictEqual({ text: 'RED' });
});

it('leaves the answer to the host where a hook fails, and logs the failure', async ($, on) => {
    const logged = countLogs(on);
    const submitted = new Recorder<string>();
    on('prompt.submit', (_, { text }) => {
        submitted.add(text);
        return { text };
    });

    expect([await submit($, 'break first'), await submit($, 'break last')]).toStrictEqual([{ text: 'break first' }, { text: 'BREAK LAST' }]);
    expect(submitted.entries).toStrictEqual(['break first', 'BREAK LAST']);
    expect(logged('hook failed')).toBe(2);
});

it('blocks a stop for one reason once a session, never while a block already runs', async ($, on) => {
    on('classic.Stop', () => ({}));
    const stop = (session: string, isActive: boolean) => $.classic.Stop({ session_id: session, stop_hook_active: isActive });
    const blocked = { block: 'review pending' };

    expect([await stop('s1', true), await stop('s1', false), await stop('s1', false), await stop('s2', false)]).toStrictEqual([{}, blocked, {}, blocked]);
});

// --- [DECLARATIONS] --------------------------------------------------------------------

it('registers the commands, tools and agents a mod declares as the host takes them', async ($, on) => {
    const registered = new Recorder<unknown>();
    on('command.register', (_, spec) => {
        registered.add(spec);
        return { value: { command: spec.name } };
    });
    on('tool.register', (_, spec) => {
        registered.add(spec);
        return { value: { tool: `mcp__sample__${spec.name}` } };
    });
    on('agent.register', (_, spec) => {
        registered.add(spec);
        return { value: { agent: `sample:${spec.name}` } };
    });
    await operate($, 'Label.read');

    expect(registered.entries).toHaveLength(4);
    expect(registered.entries).toContainEqual({ name: 'evaluate', description: 'Runs one operation', aliases: ['compute'] });
    expect(registered.entries).toContainEqual({ name: 'colors', description: 'Names colors', prompt: 'Name a color.', tools: ['Read', 'mcp__sample__double'] });
    expect(registered.entries).toContainEqual({ name: 'double', title: 'Double', description: 'Doubles a count', isReadOnly: true, inputSchema: expect.objectContaining({ type: 'object', required: ['count'], properties: { count: expect.objectContaining({ type: 'integer' }) } }) });
});

it('runs a declared tool on decoded arguments, and turns a refused argument or a failure into a denial', async ($, on) => {
    on('tool.register', (_, { name }) => ({ value: { tool: `mcp__sample__${name}` } }));
    on('tool.run', { tool: 'mcp__other__double' }, () => ({ result: 'other' }));
    const call = (tool: `mcp__${string}__${string}`, count: number | string) => $.tool.call({ tool, count });

    expect(await call('mcp__sample__double', 13)).toMatchObject({ result: { doubled: 26 } });
    expect(await call('mcp__sample__double', 'thirteen')).toMatchObject({ isError: true, text: expect.stringContaining('count') });
    expect(await call('mcp__sample__double', 101)).toMatchObject({ isError: true, text: '101 is over 100' });
    expect(await call('mcp__other__double', 13)).toMatchObject({ result: 'other' });
});

it('hides an agent declared private from the model alone', async ($, on) => {
    on('agent.offer', () => ({ isOffered: true }));
    on('agent.register', (_, { name }) => ({ value: { agent: `sample:${name}` } }));
    const offer = (agent: string) => $.agent.offer({ agent, description: 'Names colors', source: 'plugin', provider: { plugin: 'sample', tier: 'user' } });

    expect([await offer('sample:colors'), await offer('sample:other')]).toStrictEqual([{ isOffered: false }, { isOffered: true }]);
});

it(
    'reads config from the hook environment, read once, before plugin options',
    async ($, on) => {
        const reads = new Recorder<string>();
        on('process.hookEnv', () => {
            reads.add('read');
            return { value: { SHADE: 'hook' } };
        });

        expect(await operate($, 'Settings.read')).toStrictEqual({ value: { shade: 'hook', tone: 'option' } });
        expect(reads.entries).toHaveLength(1);
    },
    { options: { SHADE: 'option', TONE: 'option' } },
);

it(
    'reads config from plugin options where the hook environment cannot be read',
    async ($) => {
        expect(await operate($, 'Settings.read')).toStrictEqual({ value: { shade: 'option' } });
    },
    { options: { SHADE: 'option' } },
);

// --- [TURN_STEPS] ----------------------------------------------------------------------

const step = ($: Engine, agentId: string, model = 'sample') => $.turn.step({ turnId: 'turn-4', index: 2, model, messageCount: 5, agentId });
const collect = async (stream: ReturnType<typeof step>) => {
    const results = new Recorder<TurnStepResult>();
    const chunks = await globalThis.Array.fromAsync(
        (async function* () {
            results.add(yield* stream);
        })(),
    );
    return { chunks, result: results.entries[0] };
};

it('answers a step with chunks and the final step they add up to, sending no request', async ($) => {
    const { chunks, result } = await collect(step($, 'writer'));
    const again = await collect(step($, 'writer'));

    expect(chunks).toStrictEqual([
        { kind: 'text', index: 0, text: 'Cerulean' },
        { kind: 'tool', index: 1, id: expect.stringMatching(/^toolu_[0-9a-f]{32}$/v), name: 'Read' },
        { kind: 'input', index: 1, json: '{"file_path":"/colors"}' },
        { kind: 'stop', stopReason: 'tool_use', usage: null },
    ]);
    expect(chunks[1]).not.toStrictEqual(again.chunks[1]);
    expect(result).toStrictEqual({ turnId: 'turn-4', index: 2, answer: 'Cerulean', toolUses: [{ name: 'Read', input: { file_path: '/colors' } }], stopReason: 'tool_use', usage: null });
});

it('tells the hook of a step who asks for it, whether it is still wanted and the time it has left', async ($) => {
    const { result } = await collect(step($, 'judge'));

    expect(result?.answer).toBe('asked by engine, wanted, in less time');
});

const STEP: TurnStepResult = { turnId: 'turn-4', index: 2, answer: 'blue', toolUses: [], stopReason: 'end_turn', usage: null };
const TEXT = { kind: 'text', index: 0, text: 'blue' } as const;
const STOP = { kind: 'stop', stopReason: 'end_turn', usage: null } as const;

const answerSteps = (on: On, rest: (signal: AbortSignal) => Promise<unknown>) => {
    const events = new Recorder<'closed' | 'opened'>();
    on('turn.step', async function* (_, _step, { signal }): AsyncGenerator<Chunk<'turn.step'>, TurnStepResult> {
        events.add('opened');
        try {
            yield TEXT;
            await rest(signal);
            yield STOP;
            return STEP;
        } finally {
            events.add('closed');
        }
    });
    return events;
};
const hang = (signal: AbortSignal) => {
    const { promise, resolve } = Promise.withResolvers<void>();
    signal.addEventListener('abort', () => {
        resolve();
    });
    return promise;
};

it('hands a step on as it is or rewrites its chunks, and keeps its final step', async ($, on) => {
    const events = answerSteps(on, () => Promise.resolve());

    expect([await collect(step($, 'passer')), await collect(step($, 'caller'))]).toStrictEqual([
        { chunks: [TEXT, STOP], result: STEP },
        { chunks: [{ ...TEXT, text: 'BLUE' }, STOP], result: STEP },
    ]);
    expect(events.entries).toStrictEqual(['opened', 'closed', 'opened', 'closed']);
});

it('closes the stream of the host once however the reader of a step leaves it', async ($, on) => {
    const events = answerSteps(on, hang);
    const left = await globalThis.Array.fromAsync(['caller', 'passer'], async (agent) => {
        const before = await step($, agent).return(STEP);
        const unread = events.take();
        const between = step($, agent);
        await between.next();
        const returned = await between.return(STEP);
        const read = events.take();
        const broken = step($, agent);
        await broken.next();

        await expect(broken.throw(new Error('stopped'))).rejects.toThrow('stopped');

        return { agent, done: [before.done, returned.done], events: [unread, read, events.take()] };
    });

    expect(left).toStrictEqual(['caller', 'passer'].map((agent) => ({ agent, done: [true, true], events: [[], ['opened', 'closed'], ['opened', 'closed']] })));
});

const settler: Plugin = {
    name: 'settler',
    tier: 'prepend',
    register(on) {
        on('turn.step', {}, async function* (_, e, next) {
            const stream = next(e);
            await (e.model === 'read' || (e.model === 'awaited' && e.agentId !== 'thinker') ? stream.next() : undefined);
            const waiting = e.model === 'awaited' ? stream.next() : undefined;
            waiting?.catch(() => undefined);
            yield { kind: 'stop', stopReason: 'end_turn', usage: null };
            return { turnId: e.turnId, index: e.index, answer: 'settled', toolUses: [], stopReason: 'end_turn', usage: null };
        });
    },
};

it(
    'closes the stream of the host once, as no failure of its own, where a hook above settles the step first',
    async ($, on) => {
        const { settle } = mock.clock(on);
        const logged = countLogs(on);
        const events = answerSteps(on, hang);
        const outcomes = await globalThis.Array.fromAsync(['unread', 'read', 'awaited'], async (first) => {
            const { result } = await collect(step($, 'caller', first));
            await settle();
            return { first, answer: result?.answer, events: events.take() };
        });

        expect(outcomes).toStrictEqual([
            { first: 'unread', answer: 'settled', events: [] },
            { first: 'read', answer: 'settled', events: ['opened', 'closed'] },
            { first: 'awaited', answer: 'settled', events: ['opened', 'closed'] },
        ]);
        expect(logged('hook failed')).toBe(0);
    },
    { plugins: [settler] },
);

it(
    "stops a mod's own work in a step where a hook above settles the step first",
    async ($, on) => {
        const { settle } = mock.clock(on);
        const logged = countLogs(on);
        await operate($, 'Label.read');
        await collect(step($, 'thinker', 'awaited'));
        await settle();

        expect([logged('thinking stopped'), logged('hook failed')]).toStrictEqual([1, 0]);
    },
    { plugins: [settler] },
);
