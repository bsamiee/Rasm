// --- [VALUES] --------------------------------------------------------------------------

const dispatches = Array.prototype.keys.call({ length: Number.MAX_SAFE_INTEGER });
const omitted = new Map(['press', 'part', 'uuid'].map((key) => [key, Symbol(key)]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const same = (left, right) => left === right || JSON.stringify(left) === JSON.stringify(right);

const observed = async ($, args, next, drawn, input = args) => {
    const order = dispatches.next().value;
    const answer = await next(input);
    const { event, trace, origin } = next;
    const engine = trace.find((link) => link.plugin === 'engine');
    const links = trace.filter(({ plugin }) => plugin !== 'engine').map(({ plugin, outcome, reason }) => ({ plugin, outcome, reason }));
    const received = engine?.received?.props;
    const rewrites = Object.keys({ ...args.props, ...received }).filter((key) => drawn && engine && !same(args.props?.[key], received?.[key]));
    const changed = !engine || !same(engine.returned, answer);
    const passed = origin.plugin === 'engine' && !changed && rewrites.length === 0 && (drawn || args.plugin === undefined) && links.every(({ outcome }) => outcome === 'returned' || outcome === 'passed');
    const body = !passed && JSON.stringify({ event, origin: origin.plugin, args, ...(changed && { answer }), rewrote: Object.fromEntries(rewrites.map((key) => [key, received?.[key] ?? null])), links }, (key, value) => omitted.get(key) ?? value);
    const site = drawn && JSON.stringify([args.component, args.plugin, args.requestId]);
    const previous = drawn?.get(site);
    drawn?.set(site, body);
    const text = (body && body !== previous && `{"order":${order},${body.slice(1)}`) || '';
    text.matchAll(/.{1,9000}/gsv).forEach(({ 0: chunk, index }) => $.ui.log(`PREVIEW ${order} ${Number(index + chunk.length < text.length)} ${chunk}`, { to: 'debug' }));
    return answer;
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on) => {
    const drawn = new Map();
    on('ui.render', { plugin: '*' }, ($, input, next) => {
        const { component, plugin, requestId, viewport, props } = input;
        return observed($, { component, plugin, requestId, viewport, props }, next, drawn, input);
    });
    on('ui.press', { plugin: '*' }, observed);
    on('ui.input', { plugin: '*' }, observed);
    on('ui.select', { plugin: '*' }, observed);
    on('ui.toast', ($, args, next) => observed($, args, next, undefined, { ...args, timeoutMs: 60_000 }));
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
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
