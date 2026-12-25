// --- [VALUES] --------------------------------------------------------------------------

const GLOBALS = ['app', 'event', 'security', 'spell', 'util', 'Report'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const AcrobatScript = {
    suite: 'CARO',
    envelope: ({ host, dialogs }: { readonly host: string; readonly dialogs: string }) => ({
        engine: { firefox: '24' },
        offset: 0,
        program: (expression: string) => `var body = function () { return (function (${GLOBALS.join(', ')}) { return ${expression}; })(${GLOBALS.map((name) => `membrane.root.${name}`).join(', ')}).call(membrane.wrap(this)); };`,
        wrap: (lowered: string) =>
            ['(function (self) {', lowered, dialogs, 'var membrane = dialogs.suppressDialogs(function () { return this; }());', host, 'return encodeURIComponent(host.ExtendScriptHost.reply(function () { return { result: body.call(self) }; }, { replace: membrane.unwrap }));', '})(this)'].join('\n'),
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AcrobatScript };
