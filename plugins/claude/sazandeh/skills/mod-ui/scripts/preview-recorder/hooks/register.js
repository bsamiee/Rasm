const hidden = new Set(['press', 'part', 'uuid']);
const drawn = new Map();
let dispatch = 0;

function same(left, right) {
    return JSON.stringify(left) === JSON.stringify(right);
}

async function observed($, e, next) {
    const order = ++dispatch;
    const answer = await next(next.event === 'ui.toast' ? { ...e, timeoutMs: 60_000 } : e);
    const engine = next.trace.find((link) => link.plugin === 'engine');
    const plugins = next.trace.filter(({ plugin }) => plugin !== 'engine');
    const isRender = next.event === 'ui.render';
    const received = engine?.received?.props;
    const rewrites = isRender && engine !== undefined
        ? Object.keys({ ...e.props, ...received }).filter((key) => !same(e.props?.[key], received?.[key]))
        : [];
    const isAnswered = engine === undefined || !same(engine.returned, answer);
    if (next.origin.plugin === 'engine' && !isAnswered && rewrites.length === 0 && (isRender || e.plugin === undefined) &&
        plugins.every(({ outcome }) => outcome === 'returned' || outcome === 'passed')) {
        return answer;
    }
    const rewrote = Object.fromEntries(rewrites.map((key) => [key, received?.[key] ?? null]));
    const links = plugins.map(({ plugin, outcome, reason }) => ({ plugin, outcome, reason }));
    const site = isRender ? { component: e.component, plugin: e.plugin, requestId: e.requestId, viewport: e.viewport, props: e.props } : e;
    const body = JSON.stringify({ event: next.event, origin: next.origin.plugin, args: site, answer: isAnswered ? answer : undefined, rewrote, links }, (key, value) => (hidden.has(key) ? undefined : value));
    if (isRender) {
        const key = JSON.stringify([e.component, e.plugin, e.requestId]);
        if (drawn.get(key) === body) {
            return answer;
        }
        drawn.set(key, body);
    }
    const text = `{"order":${order},${body.slice(1)}`;
    for (const { 0: chunk, index } of text.matchAll(/.{1,9000}(?![\udc00-\udfff])/gs)) {
        $.ui.log(`PREVIEW ${order} ${index + chunk.length < text.length ? 1 : 0} ${chunk}`, { to: 'debug' });
    }
    return answer;
}

/** @type {import('claude-code').Register} */
export function register(on) {
    for (const event of ['ui.render', 'ui.press', 'ui.input', 'ui.select']) {
        on(event, { plugin: '*' }, observed);
    }
    for (const event of ['ui.toast', 'ui.status', 'ui.notice', 'ui.notify', 'ui.open', 'ui.close', 'ui.place', 'theme.set', 'audio.play', 'audio.speak', 'session.append', 'prompt.context']) {
        on(event, observed);
    }
}
