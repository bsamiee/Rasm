// --- [OPERATIONS] ----------------------------------------------------------------------

const dispatches = Array.prototype.keys.call({ length: Number.MAX_SAFE_INTEGER });
const drawn = new Map();
const hidden = new Set(['press', 'part', 'uuid']);

async function observed($, e, next) {
    const order = dispatches.next().value;
    const answer = await next(next.event === 'ui.toast' ? { ...e, timeoutMs: 60_000 } : e);
    const engine = next.trace.find((link) => link.plugin === 'engine');
    const plugins = next.trace.filter(({ plugin }) => plugin !== 'engine');
    const isRender = next.event === 'ui.render';
    const received = engine?.received?.props;
    const rewrites = isRender && engine !== undefined ? Object.keys({ ...e.props, ...received }).filter((key) => !same(e.props?.[key], received?.[key])) : [];
    const isAnswered = engine === undefined || !same(engine.returned, answer);
    const isPassed = next.origin.plugin === 'engine' && !isAnswered && rewrites.length === 0 && (isRender || e.plugin === undefined) && plugins.every(({ outcome }) => outcome === 'returned' || outcome === 'passed');
    const body = isPassed
        ? null
        : JSON.stringify(
              {
                  event: next.event,
                  origin: next.origin.plugin,
                  args: isRender ? { component: e.component, plugin: e.plugin, requestId: e.requestId, viewport: e.viewport, props: e.props } : e,
                  answer: isAnswered ? answer : undefined,
                  rewrote: Object.fromEntries(rewrites.map((key) => [key, received?.[key] ?? null])),
                  links: plugins.map(({ plugin, outcome, reason }) => ({ plugin, outcome, reason })),
              },
              (key, value) => (hidden.has(key) ? undefined : value),
          );
    const site = JSON.stringify([next.event, e.component, e.plugin, e.requestId]);
    const isRepeat = isRender && drawn.get(site) === body;
    drawn.set(site, body);
    const text = body === null || isRepeat ? '' : `{"order":${order},${body.slice(1)}`;
    text.matchAll(/.{1,9000}/gsv).forEach(({ 0: chunk, index }) => $.ui.log(`PREVIEW ${order} ${index + chunk.length < text.length ? 1 : 0} ${chunk}`, { to: 'debug' }));
    return answer;
}

function same(left, right) {
    return JSON.stringify(left) === JSON.stringify(right);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

/** @type {import('claude-code').Register} */
function register(on) {
    on('ui.render', { plugin: '*' }, observed);
    on('ui.press', { plugin: '*' }, observed);
    on('ui.input', { plugin: '*' }, observed);
    on('ui.select', { plugin: '*' }, observed);
    on('ui.toast', observed);
    on('ui.status', observed);
    on('ui.notice', observed);
    on('ui.notify', observed);
    on('ui.offer', observed);
    on('ui.open', observed);
    on('ui.close', observed);
    on('ui.place', observed);
    on('theme.set', observed);
    on('audio.play', observed);
    on('audio.speak', observed);
    on('session.append', observed);
    on('prompt.context', observed);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
