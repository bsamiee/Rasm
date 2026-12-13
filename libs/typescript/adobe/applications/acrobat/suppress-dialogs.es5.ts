// --- [TYPES] ---------------------------------------------------------------------------

type Host = Record<PropertyKey, unknown>;
type Call = (this: unknown, ...args: readonly unknown[]) => unknown;
type Answer = { readonly value: unknown } | { readonly refused: string } | undefined;
type Row = (args: readonly unknown[], owner: Host) => Answer;
interface Seen<A> {
    readonly from: unknown[];
    readonly to: A[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAME_LINE = /:(\d+)(?::\d+)?$/;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isObject = (value: unknown): value is Host => (typeof value === 'object' || typeof value === 'function') && value !== null;
const chain = (level: unknown): readonly Host[] => (isObject(level) && level !== Object.prototype ? [level].concat(chain(Object.getPrototypeOf(level))) : []);
const at = (args: readonly unknown[], index: number, name: string): unknown => {
    const [first] = args;
    return args.length === 1 && isObject(first) && !Array.isArray(first) ? first[name] : args[index];
};
const answer = (shown: boolean, value?: unknown): Answer => (shown ? { value } : undefined);
const refusal = (shown: boolean, refused: string): Answer => (shown ? { refused } : undefined);
const always =
    (value: unknown): Row =>
    () => ({ value });
const refused =
    (reason: string): Row =>
    () => ({ refused: reason });
const picked =
    (index: number, name: string, value?: unknown): Row =>
    (args) =>
        answer(at(args, index, name) === undefined, value);
const required =
    (index: number, name: string): Row =>
    (args) =>
        refusal(at(args, index, name) === undefined, `opens a file picker without ${name}`);
const flagged =
    (index: number, name: string): Row =>
    (args) =>
        refusal(at(args, index, name) === true, `shows a dialog when ${name} is true`);
const composed =
    (...rows: readonly Row[]): Row =>
    (args, owner) =>
        rows.reduce<Answer>((found, row) => found ?? row(args, owner), undefined);
const paired = <A>({ from, to }: Seen<A>, target: A, source: unknown): A => {
    from.push(source);
    to.push(target);
    return target;
};

// --- [TABLES] --------------------------------------------------------------------------

const DIALOG_ITEMS: Readonly<Record<string, true>> = { SaveAs: true, Open: true };
const APPLICATION: Readonly<Record<string, Row>> = {
    alert: (args) => {
        [at(args, 5, 'oCheckbox')].filter(isObject).forEach((checkbox) => {
            Object.defineProperty(checkbox, 'bAfterValue', { value: checkbox['bInitialValue'] === true, writable: true, enumerable: true, configurable: true });
        });
        return { value: [1, 2, 3, 2][Number(at(args, 2, 'nType') ?? 0)] ?? 1 };
    },
    response: always(null),
    browseForDoc: always(undefined),
    popUpMenu: always(null),
    popUpMenuEx: always(null),
    execDialog: always('cancel'),
    mailGetAddrs: always(undefined),
    mailMsg: (args) => answer(at(args, 0, 'bUI') !== false),
    execMenuItem: (args) => {
        const item = String(at(args, 0, 'cMenuItem'));
        return refusal(Object.prototype.hasOwnProperty.call(DIALOG_ITEMS, item), `${item} opens a dialog`);
    },
};
const OBJECTS: Readonly<Record<string, Row>> = {
    closeDoc: (args, owner) => refusal(at(args, 0, 'bNoSave') !== true && owner['dirty'] === true, `prompts to save the changes of ${String(owner['path'])}: save it first, or pass bNoSave true to discard them`),
    exportAsFDF: picked(4, 'cPath'),
    exportAsText: picked(2, 'cPath'),
    exportAsXFDF: picked(3, 'cPath'),
    exportXFAData: picked(0, 'cPath'),
    exportDataObject: composed(flagged(2, 'bAllowAuth'), picked(1, 'cDIPath')),
    importAnFDF: picked(0, 'cPath'),
    importAnXFDF: picked(0, 'cPath'),
    importXFAData: picked(0, 'cPath'),
    importSound: picked(1, 'cDIPath'),
    importIcon: picked(1, 'cDIPath', 1),
    importTextData: composed(picked(0, 'cPath', -1), picked(1, 'nRow', -2)),
    importDataObject: required(1, 'cDIPath'),
    addEmbeddedFile: required(0, 'cDIPath'),
    readFileIntoStream: required(0, 'cDIPath'),
    addAnnot: (args) => refusal(at(args, 0, 'type') === 'FileAttachment' && at(args, 0, 'cAttachmentPath') === undefined, 'opens a file picker for a FileAttachment without cAttachmentPath'),
    browseForFileToSubmit: (_args, owner) => answer(owner['fileSelect'] === true),
    buttonImportIcon: (args) => answer(at(args, 0, 'cPath') === undefined && at(args, 1, 'nPage') === undefined, 1),
    mailDoc: (args) => answer(at(args, 0, 'bUI') !== false),
    mailForm: (args) => answer(at(args, 0, 'bUI') !== false),
    mail: (args) => answer(at(args, 0, 'bUI') !== false),
    print: (args) => {
        const named = at(args, 8, 'printParams');
        const params = named === undefined && args.length === 1 ? args[0] : named;
        const constants = isObject(params) ? params['constants'] : undefined;
        const levels = isObject(constants) ? constants['interactionLevel'] : undefined;
        return answer(at(args, 0, 'bUI') !== false && (isObject(levels) && isObject(params) ? params['interactive'] === levels['full'] : true));
    },
    applyRedactions: (args) => answer(at(args, 2, 'bShowConfirmation') === true, false),
    signatureSign: (args) => answer(at(args, 3, 'bUI') === true || (typeof at(args, 2, 'nUI') === 'number' && at(args, 2, 'nUI') !== 0), false),
    saveAs: flagged(4, 'bPromptToOverwrite'),
    submitForm: flagged(12, 'cPassword'),
    certifyInvisibleSign: flagged(3, 'bUI'),
    timestampSign: flagged(2, 'bUI'),
    encryptForRecipients: flagged(2, 'bUI'),
    encryptUsingPolicy: flagged(3, 'bUI'),
    embedDocAsDataObject: flagged(3, 'bUI'),
    getDataObjectContents: flagged(1, 'bAllowAuth'),
    signatureValidate: flagged(1, 'bUI'),
    login: flagged(3, 'bUI'),
    newUser: flagged(4, 'bUI'),
    connect: flagged(1, 'bUI'),
    search: flagged(3, 'bUI'),
    getSecurityPolicies: flagged(0, 'bUI'),
    importFromFile: flagged(2, 'bUI'),
    importSettings: always(-1),
    check: always(false),
    checkText: refused('opens the spelling dialog'),
    customDictionaryExport: refused('opens a folder picker'),
    chooseRecipientsDialog: refused('opens the recipients dialog'),
    chooseSecurityPolicy: refused('opens the security policy dialog'),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const suppressDialogs = (root: Host) => {
    const start = Number((new Error('suppressDialogs') as Error & { readonly lineNumber?: number }).lineNumber);
    const crossed: Seen<unknown> = { from: [], to: [] };
    const guarded = (run: () => unknown): unknown => {
        try {
            return run();
        } catch (error) {
            const stack = isObject(error) ? error['stack'] : undefined;
            const line = (typeof stack === 'string' ? stack.split('\n') : []).reduce<number | undefined>((found, frame) => {
                const number = Number(FRAME_LINE.exec(frame)?.[1]);
                return found ?? (number < start ? number : undefined);
            }, undefined);
            throw isObject(error) && line !== undefined && error['line'] === undefined ? Object.defineProperty(error, 'line', { value: line, writable: true, enumerable: true, configurable: true }) : error;
        }
    };
    const toHost = (value: unknown, seen: Seen<Host>): unknown => {
        const held = crossed.to.indexOf(value);
        const copied = seen.from.indexOf(value);
        return held === -1 && copied === -1 && isObject(value)
            ? typeof value === 'function'
                ? toHost(
                      paired(crossed, value, function bridge(this: unknown, ...args: readonly unknown[]): unknown {
                          return toHost((value as Call).apply(wrap(this), args.map(wrap)), { from: [], to: [] });
                      }),
                      seen,
                  )
                : Array.isArray(value) || Object.getPrototypeOf(value) === Object.prototype
                  ? Object.keys(value).reduce((made, key) => Object.defineProperty(made, key, { value: toHost(value[key], seen), writable: true, enumerable: true, configurable: true }), paired(seen, Array.isArray(value) ? ([] as unknown as Host) : {}, value))
                  : value
            : held === -1
              ? copied === -1
                  ? value
                  : seen.to[copied]
              : crossed.from[held];
    };
    const rowsOf = (owner: unknown) => (owner === root['app'] ? APPLICATION : OBJECTS);
    const callable = (real: Call, owner: Host | undefined, member: string): Call => {
        const table = rowsOf(owner);
        const row = owner !== undefined && Object.prototype.hasOwnProperty.call(table, member) ? table[member] : undefined;
        const made = function (this: unknown, ...args: readonly unknown[]): unknown {
            const answered = row === undefined || owner === undefined ? undefined : row(args, owner);
            if (answered !== undefined && 'refused' in answered) {
                throw { _tag: 'IllegalArgument', message: `${member} ${answered.refused}` };
            }
            const seen: Seen<Host> = { from: [], to: [] };
            const hosted = args.map((arg) => toHost(arg, seen));
            const constructed = this instanceof made;
            const receiver = owner ?? toHost(this, seen);
            return answered === undefined ? wrap(guarded(() => (constructed ? new (Function.prototype.bind.apply(real, [undefined, ...hosted]) as new () => unknown)() : real.apply(receiver, hosted)))) : answered.value;
        };
        return made;
    };
    const wrap = (value: unknown): unknown => {
        const held = crossed.from.indexOf(value);
        return held === -1 && isObject(value) && !Array.isArray(value)
            ? typeof value === 'function'
                ? paired(crossed, callable(value, undefined, ''), value)
                : Object.keys(rowsOf(value))
                      .filter((name) => name in value)
                      .concat(...chain(value).map((level) => Object.getOwnPropertyNames(level)))
                      .reduce<unknown>(
                          (made, name) =>
                              Object.defineProperty(made, name, {
                                  enumerable: true,
                                  configurable: true,
                                  get: () => {
                                      const read = guarded(() => value[name]);
                                      return typeof read === 'function' ? callable(read as Call, value, name) : wrap(read);
                                  },
                                  set: (written: unknown) => {
                                      guarded(() => {
                                          value[name] = toHost(written, { from: [], to: [] });
                                      });
                                  },
                              }),
                          paired(crossed, {}, value),
                      )
            : held === -1
              ? Array.isArray(value)
                  ? value.map(wrap)
                  : value
              : crossed.to[held];
    };
    return {
        root: wrap(root),
        wrap,
        unwrap: (value: unknown): unknown => {
            const held = crossed.to.indexOf(value);
            return held === -1 ? value : crossed.from[held];
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suppressDialogs };
