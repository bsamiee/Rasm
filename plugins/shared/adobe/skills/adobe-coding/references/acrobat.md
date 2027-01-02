# [ACROBAT]

Apple event `do script` of suite `CARO` runs JavaScript in Acrobat's SpiderMonkey 24 engine.

## [01]-[RUNTIME]

- Engine holds ES5 and arrow functions, so sources swc lowers for `firefox: '24'` run with no polyfill or AST rewrite
- Engine lacks `let` and ExtendScript's `$`, `File`, and `reflect`
- `do script` executes privileged with `this` naming the front document (or `Root` when none is open), and `global` properties persist across calls
- Uncaught throws and syntax errors return Apple event error `-1708` with no text, so scripts catch their throws and reply with their message and line
- `error.lineNumber` counts the first line of a script as 0, and lines taken as distances from an `Error` created on that line hold for any count
- Passing `acrohelp` to any native method throws `HelpError` with `extMessage` listing `name: type` parameters (optional parameters in brackets)

## [02]-[DIALOG_MEMBRANE]

Replacing `app.alert` opens the native alert dialog, as Acrobat holds no setting suppressing dialogs. Function parameters shadow host globals with proxies built by ES5 `Object.defineProperty`, and `this` enters wrapped:

```ts
const wrapScript = (names: readonly string[], expression: string, library: string, host: string) =>
    [
        '(function (self) { var origin = new Error();',
        `var program = function (${names.join(', ')}) { return ${expression}; };`,
        library,
        host,
        'var membrane = suppression.suppressDialogs(function () { return this; }(), origin);',
        'return encodeURIComponent(host.reply(function () { return membrane.run(program, self); }, { replace: membrane.unwrap }));',
        '})(this)',
    ].join('\n');
```

`expression` is a lowered function expression, `library` holds the bundled membrane exporting `suppressDialogs`, and `host` holds a reply encoder. `run` calls the program with a proxy per name:
- Shadow objects (`app`, `event`, `Net`, `Report`, `security`, `SOAP`, `spell`, `util`) and document members, as `print()` reaches the front document
- Define accessors once per prototype and read the original from the receiver, so objects of one class share them
- Pair originals with proxies to keep identity, unwrap arguments, wrap the receiver and arguments of callbacks, and forward constructor calls
- Pass an argument holding no proxy as it is, as Acrobat writes answers into some (`oRespHeader`)
- Return `info` and `global` unwrapped, as scripts add properties to both
- Read the line of a throw from the first frame between `origin` and the membrane, or from the running call where an error holds no stack

Rules per method read the argument that opens its dialog, by position or from one object literal:
- Dialogs with a cancelled answer return it: `alert` (button code), `response` (`null`), `execDialog` (`'cancel'`), `importIcon` (`1`)
- Dialogs without one throw a refusal naming the argument to pass (`importDataObject` without `cDIPath`, `saveAs` with `bPromptToOverwrite`)
- `closeDoc` and menu item `Close` prompt for a document that is `dirty` or has `requiresFullSave`, `bNoSave` discarding its changes
- `print` opens a dialog unless `bUI` is false, `interactive` is `automatic` or `silent`, or `fileName` is set
- `exportDataObject` prompts for a path unless `nLaunch` is 2, and warns before it launches a file other than PDF
- `SOAP.request` and `Net.HTTP.request` ask for a user name on a server's challenge unless `oAuthenticate` holds one
