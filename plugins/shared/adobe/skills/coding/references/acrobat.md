# [ACROBAT]

Apple event `do script` of suite `CARO` runs JavaScript in Acrobat's SpiderMonkey 24 engine.

## [01]-[RUNTIME]

- Engine holds ES5 and arrow functions, so sources swc lowers for `firefox: '24'` run with no polyfill or AST rewrite
- Engine lacks `let` and ExtendScript's `$`, `File`, and `reflect`
- `do script` executes privileged with `this` naming the front document (or `Root` when none is open), and `global` properties persist across calls
- Uncaught throws and syntax errors return Apple event error `-1708` with no text, so the envelope catches throws and reads `error.lineNumber`, which counts the first line of the script as 0
- Passing `acrohelp` to any native method throws `HelpError` with `extMessage` listing `name: type` parameters (optional parameters in brackets)

## [02]-[DIALOG_MEMBRANE]

Replacing `app.alert` opens the native alert dialog, as Acrobat holds no setting suppressing dialogs. Function parameters shadow host globals with ES5 `Object.defineProperty` proxies intercepting modal methods, and `this` enters wrapped:

```ts
const MODAL_GLOBALS = ['app', 'event', 'security', 'spell', 'util', 'Report'];

const buildAcrobatEnvelope = (expression: string, host: string, dialogs: string) => {
    const proxies = MODAL_GLOBALS.map((name) => `membrane.root.${name}`);
    const shadowed = `(function (${MODAL_GLOBALS.join(', ')}) { return ${expression}; })(${proxies.join(', ')})`;
    return [
        '(function (self) {',
        `var body = function () { return ${shadowed}.call(membrane.wrap(this)); };`,
        dialogs,
        'var membrane = dialogs.suppressDialogs(function () { return this; }());',
        host,
        'return encodeURIComponent(host.reply(function () { return body.call(self); }, { replace: membrane.unwrap }));',
        '})(this)',
    ].join('\n');
};
```

`expression` is a lowered function expression, `dialogs` holds the bundled membrane exporting `suppressDialogs`, and `host` holds a reply encoder unwrapping proxy objects through `membrane.unwrap` before serialization:
- Define enumerable, configurable getters and setters on each proxy across own, prototype-chain, and guarded method names
- Proxy returned host objects recursively, keeping `app` guard tables separate from document and object tables
- Intercept `app` modals: `alert` (button code, `oCheckbox.bAfterValue`), `response` (`null`), `execDialog` (`'cancel'`), `popUpMenu` (`null`)
- Intercept `app.browseForDoc` (`undefined`), `mailMsg` (`bUI !== false`), and `execMenuItem` (refusing `SaveAs` and `Open`)
- Intercept document modals: dirty `closeDoc` without `bNoSave: true`, `saveAs` with `bPromptToOverwrite: true`, and interactive `print`
- Intercept `applyRedactions`, `signatureSign`, and import/export/attachment calls missing required `cPath`, `cDIPath`, or `cAttachmentPath`
- Maintain paired real-to-proxy tables to unwrap outbound arguments, re-wrap callback `this` and arguments, and forward constructor calls
- Record `new Error().lineNumber` at membrane creation to extract caller stack frames above that membrane as body line
