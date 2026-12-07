# [ACROBAT]

Acrobat runs JavaScript in SpiderMonkey 24 with no UXP runtime, invoked externally through `CARO` Apple event `do script`.

## [01]-[RUNTIME]

- Lower `*.es5.ts` sources (`lib: ["es5"]`) with swc `env: { targets: { firefox: '24' } }`, requiring neither `es5-shim` nor ExtendScript rewrites
- SpiderMonkey 24 supports ES5 (`JSON`, `Object.defineProperty`, `Array.isArray`, `Function.prototype.bind`), `util`, `eval`, and arrow functions
- Engine omits `let`, `$`, `File`, and `reflect`
- `do script` executes privileged with `this` naming the front document (or `Root` when none is open), and `global` properties persist across calls
- Uncaught throws and syntax errors return Apple event error `-1708` with no text; catch throws in the wrapper and read `error.lineNumber`
- Passing `acrohelp` to any native method throws `HelpError` with `extMessage` listing `name: type` parameters (optional parameters in brackets)
- AdobeDocs `acrobat-pdfl-sdk` `jsapiref` is the object model reference

## [02]-[DIALOG_MEMBRANE]

Acrobat exposes no global dialog-suppression setting, and replacing `app.alert` opens the native alert dialog. Intercept modal methods by passing ES5 `Object.defineProperty` getter/setter proxies as IIFE parameters shadowing host globals and wrapping `this`:

```ts
const SHADOWED_GLOBALS = ['app', 'event', 'security', 'spell', 'util', 'Report'];

const buildAcrobatEnvelope = (expression: string, host: string, dialogs: string) => {
    const program = `var body = function () { return (function (${SHADOWED_GLOBALS.join(', ')}) { return ${expression}; })(${SHADOWED_GLOBALS.map((name) => `membrane.root.${name}`).join(', ')}).call(membrane.wrap(this)); };`;
    return [
        '(function (self) {',
        program,
        dialogs,
        'var membrane = dialogs.suppressDialogs(function () { return this; }());',
        host,
        'return encodeURIComponent(host.reply(function () { return body.call(self); }, { replace: membrane.unwrap }));',
        '})(this)',
    ].join('\n');
};
```

`dialogs` holds the bundled `*.es5.ts` membrane exporting `suppressDialogs`, and `host` holds a reply encoder unwrapping proxy objects via `membrane.unwrap` before serialization:
- Define enumerable, configurable getters and setters on each proxy across own, prototype-chain, and guarded method names
- Proxy returned host objects recursively, keeping `app` guard tables separate from document and object tables
- Intercept `app` modals: `alert` (button code, `oCheckbox.bAfterValue`), `response` (`null`), `execDialog` (`'cancel'`), `popUpMenu` (`null`)
- Intercept `app.browseForDoc` (`undefined`), `mailMsg` (`bUI !== false`), and `execMenuItem` (refusing `SaveAs` and `Open`)
- Intercept document modals: dirty `closeDoc` without `bNoSave: true`, `saveAs` with `bPromptToOverwrite: true`, and interactive `print`
- Intercept `applyRedactions`, `signatureSign`, and import/export/attachment calls missing required `cPath`, `cDIPath`, or `cAttachmentPath`
- Maintain paired real-to-proxy tables to unwrap outbound arguments, re-wrap callback `this` and arguments, and forward constructor calls
- Record `new Error().lineNumber` at membrane creation to extract caller stack frames above that membrane as body line
