// --- [VALUES] --------------------------------------------------------------------------

const omitted = new Map(['press', 'part', 'uuid'].map((key) => [key, Symbol(key)]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const same = (left, right) => left === right || JSON.stringify(left) === JSON.stringify(right);
const rewrites = (original, received) =>
    Object.keys({ ...original, ...received })
        .filter((key) => !same(original?.[key], received?.[key]))
        .map((key) => [key, received?.[key] ?? null]);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const register = (on) => {
    const drawn = new Map();
    const dispatches = Array.prototype.keys.call({ length: Number.MAX_SAFE_INTEGER });
    const observe = async ($, args, next, cache, payload = args) => {
        const order = dispatches.next().value;
        const answer = await next(payload);
        const { event, trace, origin } = next;
        const engine = trace.find(({ plugin }) => plugin === 'engine');
        const props = engine?.received?.props;
        const edits = (cache && engine && props !== args.props && rewrites(args.props, props)) || [];
        const changed = !engine || !same(engine.returned, answer);
        const external = origin.plugin !== 'engine' || (!cache && args.plugin !== undefined);
        const plugins = trace.filter(({ plugin }) => plugin !== 'engine');
        const visible = external || changed || edits.length || plugins.some(({ outcome }) => outcome !== 'returned' && outcome !== 'passed');
        const body = visible && JSON.stringify({ event, origin: origin.plugin, args, ...(changed && { answer }), rewrote: Object.fromEntries(edits), links: plugins.map(({ plugin, outcome, reason }) => ({ plugin, outcome, reason })) }, (key, value) => omitted.get(key) ?? value);
        const site = cache && JSON.stringify([args.component, args.plugin, args.requestId]);
        const previous = cache?.get(site);
        cache?.set(site, body);
        const text = (body && body !== previous && `{"order":${order},${body.slice(1)}`) || '';
        text.matchAll(/.{1,9000}/gsv).forEach(({ 0: chunk, index }) => $.ui.log(`PREVIEW ${order} ${Number(index + chunk.length < text.length)} ${chunk}`, { to: 'debug' }));
        return answer;
    };
    on('ui.render', { plugin: '*' }, ($, input, next) => {
        const { component, plugin, requestId, viewport, props } = input;
        return observe($, { component, plugin, requestId, viewport, props }, next, drawn, input);
    });
    on('ui.press', { plugin: '*' }, observe);
    on('ui.input', { plugin: '*' }, observe);
    on('ui.select', { plugin: '*' }, observe);
    on('ui.toast', ($, args, next) => observe($, args, next, undefined, { ...args, timeoutMs: 60_000 }));
    on('ui.status', observe);
    on('ui.notice', observe);
    on('ui.notify', observe);
    on('ui.offer', observe);
    on('ui.open', observe);
    on('ui.close', observe);
    on('ui.place', observe);
    on('theme.set', observe);
    on('audio.play', observe);
    on('audio.speak', observe);
    on('session.append', observe);
    on('prompt.context', observe);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { register };
