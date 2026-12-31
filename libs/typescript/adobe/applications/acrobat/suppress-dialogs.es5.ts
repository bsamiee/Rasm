// --- [VALUES] --------------------------------------------------------------------------

const FRAME = /(?:@|\(|at )([^(@]*?):(\d+)(?::\d+)?\)?$/;
const MENU_DIALOGS = ['AcroSendMail:SendMail', 'AddFileAttachment', 'CropPages', 'DeletePages', 'ExtractPages', 'GeneralInfo', 'GeneralPrefs', 'GoToPage', 'InsertPages', 'Open', 'PageSetup', 'Print', 'ReplacePages', 'RotatePages', 'SaveAs', 'Scan', 'Spelling:Check', 'Web2PDF:OpenURL', 'ZoomTo'];
const OPEN_RECORDS = ['global', 'info'];
const ORIGINAL = 'original of proxy';

// --- [TYPES] ---------------------------------------------------------------------------

type Answer = { readonly value: unknown } | undefined;
type Call = (this: unknown, ...args: readonly unknown[]) => unknown;
type Host = Record<PropertyKey, unknown>;
type Rule = (args: readonly unknown[], owner: Host, member: string, root: Host) => Answer;
type Rules = Readonly<Record<string, Rule>>;

interface ObjectPairs {
    readonly originals: unknown[];
    readonly counterparts: unknown[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const define = (target: Host, name: PropertyKey, value: unknown): Host => Object.defineProperty(target, name, { value, writable: true, enumerable: true, configurable: true });
const isObject = (value: unknown): value is Host => (typeof value === 'object' || typeof value === 'function') && value !== null;
const owns = (value: object, name: string): boolean => Object.prototype.hasOwnProperty.call(value, name);

const readFrames = (error: unknown) =>
    String(isObject(error) ? error['stack'] : '')
        .split('\n')
        .map((frame) => FRAME.exec(frame) ?? [])
        .map(([, file, line]) => ({ file, line: Number(line) }))
        .filter(({ line }) => isFinite(line));

const [LIBRARY] = readFrames(new Error('first line of this library'));

const readLines = (error: unknown): readonly number[] =>
    readFrames(error)
        .filter(({ file }) => file === LIBRARY?.file)
        .map(({ line }) => line);

// --- [DIALOG_RULES]

const readArgument = (args: readonly unknown[], index: number, name: string): unknown => {
    const [first] = args;
    return (args.length === 1 && isObject(first) && !Array.isArray(first) ? first[name] : args[index]) ?? undefined;
};

const cancelWhen = (opensDialog: boolean, value?: unknown): Answer => (opensDialog ? { value } : undefined);

const refuseWhen = (opensDialog: boolean, message: string): Answer => {
    if (opensDialog) {
        throw { _tag: 'IllegalArgument', message };
    }
    return undefined;
};

const refuseUnsaved = (document: Host, member: string, discards = false) => refuseWhen(!discards && (document['dirty'] === true || document['requiresFullSave'] === true), `${member} prompts to save the changes of ${String(document['path'])}: save it first, or discard them with closeDoc(true)`);

const answerWith =
    (value: unknown): Rule =>
    () => ({ value });

const cancelWithout =
    (index: number, name: string, value?: unknown): Rule =>
    (args) =>
        cancelWhen(readArgument(args, index, name) === undefined, value);

const refuseWhenTrue =
    (index: number, name: string): Rule =>
    (args, _owner, member) =>
        refuseWhen(Boolean(readArgument(args, index, name)), `${member} shows a dialog when ${name} is true`);

const refuseWith =
    (reason: string): Rule =>
    (_args, _owner, member) =>
        refuseWhen(true, `${member} ${reason}`);

const refuseWithout =
    (index: number, name: string): Rule =>
    (args, _owner, member) =>
        refuseWhen(readArgument(args, index, name) === undefined, `${member} opens a file picker without ${name}`);

const cancelMailDialog: Rule = (args) => cancelWhen(Boolean(readArgument(args, 0, 'bUI') ?? true));
const refuseWithoutCredentials: Rule = (args, _owner, member) => refuseWhen(![readArgument(args, 0, 'oAuthenticate')].concat(args).some((argument) => isObject(argument) && 'Username' in argument), `${member} asks for a user name where the server wants one: pass oAuthenticate with Username and Password`);

const APPLICATION_RULES: Rules = {
    alert: (args) => {
        [readArgument(args, 5, 'oCheckbox')].filter(isObject).forEach((checkbox) => {
            define(checkbox, 'bAfterValue', checkbox['bInitialValue'] === true);
        });
        return { value: [1, 2, 3, 2][Number(readArgument(args, 2, 'nType') ?? 0)] ?? 1 };
    },
    response: answerWith(null),
    browseForDoc: answerWith(undefined),
    popUpMenu: answerWith(null),
    popUpMenuEx: answerWith(null),
    execDialog: answerWith('cancel'),
    mailGetAddrs: answerWith(undefined),
    mailMsg: cancelMailDialog,
    execMenuItem: (args, _owner, member, root) => {
        const item = String(readArgument(args, 0, 'cMenuItem'));
        const document = readArgument(args, 1, 'oDoc');
        return item === 'Close' ? refuseUnsaved(isObject(document) ? document : root, `${member} ${item}`) : refuseWhen(MENU_DIALOGS.indexOf(item) !== -1, `${member} ${item} opens a dialog`);
    },
};

const OBJECT_RULES: Rules = {
    closeDoc: (args, owner, member) => refuseUnsaved(owner, member, Boolean(readArgument(args, 0, 'bNoSave'))),
    exportAsFDF: cancelWithout(4, 'cPath'),
    exportAsText: cancelWithout(2, 'cPath'),
    exportAsXFDF: cancelWithout(3, 'cPath'),
    exportXFAData: cancelWithout(0, 'cPath'),
    exportDataObject: (args, owner, member) => {
        const launch = Number(readArgument(args, 3, 'nLaunch') ?? 0);
        const attached = launch > 0 ? (owner['getDataObject'] as Call).call(owner, readArgument(args, 0, 'cName')) : undefined;
        const file = isObject(attached) ? String(attached['path']) : '';
        return (
            refuseWhen(file !== '' && !/\.pdf$/i.test(file), `${member} warns before it launches ${file}, which is no PDF`) ??
            refuseWhen(Boolean(readArgument(args, 2, 'bAllowAuth')), `${member} asks for authorization when bAllowAuth is true`) ??
            cancelWhen(launch !== 2 && readArgument(args, 1, 'cDIPath') === undefined)
        );
    },
    importAnFDF: cancelWithout(0, 'cPath'),
    importAnXFDF: cancelWithout(0, 'cPath'),
    importXFAData: cancelWithout(0, 'cPath'),
    importSound: cancelWithout(1, 'cDIPath'),
    importIcon: cancelWithout(1, 'cDIPath', 1),
    importTextData: (args) => cancelWhen(readArgument(args, 0, 'cPath') === undefined, -1) ?? cancelWhen(readArgument(args, 1, 'nRow') === undefined, -2),
    importDataObject: refuseWithout(1, 'cDIPath'),
    addAnnot: (args, _owner, member) => refuseWhen(readArgument(args, 0, 'type') === 'FileAttachment' && readArgument(args, 0, 'cAttachmentPath') === undefined, `${member} opens a file picker for a FileAttachment without cAttachmentPath`),
    mailDoc: cancelMailDialog,
    mailForm: cancelMailDialog,
    print: (args) => {
        const params = readArgument(args, 8, 'printParams') ?? args[0];
        const constants = isObject(params) ? params['constants'] : undefined;
        const levels = isObject(constants) ? constants['interactionLevel'] : undefined;
        return cancelWhen(isObject(params) && isObject(levels) ? params['interactive'] === levels['full'] && (params['fileName'] ?? '') === '' : Boolean(readArgument(args, 0, 'bUI') ?? true));
    },
    applyRedactions: (args) => cancelWhen(Boolean(readArgument(args, 2, 'bShowConfirmation')), false),
    saveAs: refuseWhenTrue(4, 'bPromptToOverwrite'),
    certifyInvisibleSign: refuseWhenTrue(3, 'bUI'),
    timestampSign: refuseWhenTrue(2, 'bUI'),
    encryptForRecipients: refuseWhenTrue(2, 'bUI'),
    encryptUsingPolicy: (args) => cancelWhen(Boolean(readArgument(args, 3, 'bUI')), { errorCode: 2 }),
    embedDocAsDataObject: refuseWhenTrue(3, 'bUI'),
    getDataObjectContents: refuseWhenTrue(1, 'bAllowAuth'),
    addEmbeddedFile: refuseWithout(0, 'cDIPath'),
    alertFileNotFound: answerWith(false),
    alertSelectFailed: answerWith(false),
    browseForFileToSubmit: (_args, owner) => cancelWhen(owner['fileSelect'] === true),
    buttonImportIcon: (args) => cancelWhen(readArgument(args, 0, 'cPath') === undefined && readArgument(args, 1, 'nPage') === undefined, 1),
    check: answerWith(false),
    checkText: refuseWith('opens the spelling dialog'),
    chooseRecipientsDialog: refuseWith('opens the recipients dialog'),
    chooseSecurityPolicy: answerWith(null),
    connect: refuseWhenTrue(1, 'bUI'),
    customDictionaryExport: refuseWith('opens a folder picker'),
    getSecurityPolicies: refuseWhenTrue(0, 'bUI'),
    importFromFile: refuseWhenTrue(2, 'bUI'),
    importSettings: answerWith(-1),
    login: refuseWhenTrue(3, 'bUI'),
    mail: cancelMailDialog,
    newUser: refuseWhenTrue(4, 'bUI'),
    readFileIntoStream: refuseWithout(0, 'cDIPath'),
    request: refuseWithoutCredentials,
    response: refuseWithoutCredentials,
    search: refuseWhenTrue(3, 'bUI'),
    signatureSign: (args) => {
        const dialog = readArgument(args, 2, 'nUI');
        return cancelWhen(readArgument(args, 3, 'bUI') === true || (typeof dialog === 'number' && dialog !== 0), false);
    },
    signatureValidate: refuseWhenTrue(1, 'bUI'),
    submitForm: (args, _owner, member) => refuseWhen(readArgument(args, 12, 'cPassword') === true, `${member} asks for a password when cPassword is true and none was entered`),
};

const NAMES = ['app', 'event', 'Net', 'Report', 'security', 'SOAP', 'spell', 'util', 'addField', 'extractPages', 'getField', 'openDataObject'].concat(Object.keys(OBJECT_RULES));

// --- [MEMBRANE]

const suppressDialogs = (root: Host, origin?: Error) => {
    const application = root['app'];
    const [firstLine = 0] = readLines(origin);
    const proxies: ObjectPairs = { originals: [Object.prototype], counterparts: [Object.prototype] };
    const rulesOf = (owner: unknown) => (owner === application ? APPLICATION_RULES : OBJECT_RULES);

    const locate = (error: unknown): unknown => {
        const [line] = readLines(error)
            .concat(readLines(new Error('call of the program')))
            .filter((scriptLine) => scriptLine > firstLine && scriptLine < (LIBRARY?.line ?? 0))
            .map((scriptLine) => scriptLine - firstLine);
        return isObject(error) && error['line'] === undefined && line !== undefined ? define(error, 'line', line) : error;
    };

    const attempt = (run: (nativeArgs: readonly unknown[]) => unknown, args: readonly unknown[]): unknown => {
        const copies = makePairs();
        try {
            return run(args.map((arg) => unwrap(arg, copies)));
        } catch (error) {
            throw locate(error);
        }
    };

    const unwrap = (value: unknown, copies = makePairs()): unknown => (holdsProxy(value, []) ? (value[ORIGINAL] ?? proxies.originals[proxies.counterparts.indexOf(value)] ?? copies.counterparts[copies.originals.indexOf(value)] ?? convert(value, copies)) : value);
    const convert = (value: Host, copies: ObjectPairs): unknown => (typeof value === 'function' ? bridge(value) : Object.keys(value).reduce((copy, key) => define(copy, key, unwrap(value[key], copies)), pair(copies, value, (Array.isArray(value) ? [] : {}) as Host)));

    const bridge = (callback: Call): Call => {
        const hostCallback: Call = function (this: unknown, ...args) {
            return unwrap(callback.apply(wrap(this), args.map(wrap)));
        };
        pair(proxies, hostCallback, callback);
        return hostCallback;
    };

    const wrap = (value: unknown): unknown => (isObject(value) ? (proxies.counterparts[proxies.originals.indexOf(value)] ?? expose(value)) : value);
    const expose = (value: Host): unknown => (Array.isArray(value) ? value.map(wrap) : typeof value === 'function' ? pair(proxies, value, method(value as Call, '')) : mirror(value));

    const method = (real: Call, member: string, owner?: Host): Call => {
        const rules = rulesOf(owner);
        const rule = owns(rules, member) ? rules[member] : undefined;
        const proxyMethod: Call = function (this: unknown, ...args) {
            const receiver = owner ?? unwrap(this);
            return (rule?.(args, receiver as Host, member, root) ?? { value: wrap(attempt((nativeArgs) => (this instanceof proxyMethod ? new (Function.prototype.bind.apply(real, [undefined, ...nativeArgs]) as new () => unknown)() : real.call(receiver, ...nativeArgs)), args)) }).value;
        };
        return proxyMethod;
    };

    const mirror = (original: Host): Host => {
        const proxy = pair(proxies, original, Object.create(wrap(Object.getPrototypeOf(original)) as object | null) as Host);
        Object.defineProperty(proxy, ORIGINAL, { value: original });
        Object.keys(rulesOf(original))
            .filter((name) => name in original && !(name in proxy) && !owns(original, name))
            .concat(Object.getOwnPropertyNames(original))
            .forEach((name) => {
                Object.defineProperty(proxy, name, {
                    enumerable: Object.prototype.propertyIsEnumerable.call(original, name),
                    configurable: true,
                    get(this: Host) {
                        const owner = this[ORIGINAL] as Host;
                        const member = attempt(() => owner[name], []);
                        return typeof member === 'function' ? method(member as Call, name, owner) : OPEN_RECORDS.indexOf(name) === -1 ? wrap(member) : member;
                    },
                    set(this: Host, value: unknown) {
                        attempt(
                            ([nativeValue]) => {
                                (this[ORIGINAL] as Host)[name] = nativeValue;
                            },
                            [value],
                        );
                    },
                });
            });
        return proxy;
    };

    return {
        names: NAMES,
        run: (program: Call, self: unknown): unknown => {
            const front = wrap(root) as Host;
            try {
                return (program(...NAMES.map((name) => front[name])) as Call).call(wrap(self));
            } catch (error) {
                throw locate(error);
            }
        },
        wrap,
        unwrap: (value: object): unknown => (value as Host)[ORIGINAL] ?? value,
    };
};

const makePairs = (): ObjectPairs => ({ originals: [], counterparts: [] });

const pair = <A>({ originals, counterparts }: ObjectPairs, original: unknown, counterpart: A): A => {
    originals.push(original);
    counterparts.push(counterpart);
    return counterpart;
};

const isLiteral = (value: Host): boolean => Array.isArray(value) || Object.getPrototypeOf(value) === Object.prototype;
const holdsProxy = (value: unknown, above: readonly unknown[]): value is Host => isObject(value) && above.indexOf(value) === -1 && (typeof value === 'function' || owns(value, ORIGINAL) || (isLiteral(value) && Object.keys(value).some((key) => holdsProxy(value[key], above.concat([value])))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { suppressDialogs };
