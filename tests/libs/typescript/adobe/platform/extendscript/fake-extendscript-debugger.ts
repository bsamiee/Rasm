import { Effect, Option, Record, Result, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const PRIVATE = 0xe0_00;

// --- [TYPES] ---------------------------------------------------------------------------

interface Value {
    readonly type: string;
    readonly value: string;
    readonly readonly?: boolean;
}
interface Thrown {
    readonly error: string;
    readonly id?: number;
    readonly file?: string;
    readonly line?: number;
}
interface Settings {
    readonly engines: readonly string[];
    readonly running: boolean;
    readonly stopped: boolean;
    readonly frames: readonly { readonly file: string; readonly line: number; readonly type?: 'compiled'; readonly name?: string; readonly source?: string }[];
    readonly properties: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, Value>>;
    readonly evaluations: Record.ReadonlyRecord<string, Value | Thrown>;
    readonly refusedLines: readonly number[];
    readonly syntaxError?: { readonly errorText: string; readonly line: number; readonly col1: number; readonly col2: number };
}
type Handler = { readonly handleDebugProtocolMessage: (reason: number, message: { readonly sender: string; readonly body: string }) => boolean };

class FakeExtendScriptDebugger {
    readonly specifier = 'indesign-20.064';
    readonly commands: Xml.Element[] = [];
    readonly launched = Promise.withResolvers<{ readonly source: string; readonly debug: number; readonly file: string }>();
    readonly finished = Promise.withResolvers<Value | Thrown>();
    readonly closed = Promise.withResolvers<void>();
    readonly settings: Settings;
    frames: Settings['frames'];
    flags = 0;
    frame = 0;
    breakpoints: readonly Xml.Element[] = [];
    readonly #handlers = new Set<Handler>();
    readonly #answers: Record.ReadonlyRecord<string, (command: Xml.Element) => Option.Option<Xml.Element> | Promise<Option.Option<Xml.Element>>>;

    constructor(settings: Partial<Settings> = {}) {
        this.settings = { engines: ['main'], running: true, stopped: false, frames: [], properties: {}, evaluations: {}, refusedLines: [], ...settings };
        this.frames = this.settings.frames;
        const engine = 'main';
        const place = (breakpoints: Xml.Element) => {
            this.breakpoints = Xml.children(breakpoints, 'breakpoint');
            this.#flag(breakpoints);
        };
        const resume = (command: Xml.Element) => {
            this.#flag(command);
            this.frame = 0;
            return Option.none<Xml.Element>();
        };
        const answer = (outcome: Value | Thrown | undefined) => (outcome === undefined ? refuse('Cannot resolve reference') : Option.some(element('evalresult', { engine }, outcomeOf(outcome))));
        const launch = async (command: Xml.Element, source: string, file: string) => {
            Xml.children(command, 'breakpoints').forEach(place);
            this.launched.resolve({ source, debug: Number(command.attributes['debug']), file });
            return answer(await this.finished.promise);
        };
        this.#answers = {
            connect: () => Option.some(element('engines', {}, ...this.settings.engines.map((name) => element('engine', { name })))),
            breakpoints: (command) => {
                place(command);
                return Option.none();
            },
            'get-breakpoints': () => Option.some(element('breakpoints', { flags: this.flags, engine }, ...this.breakpoints.filter(({ attributes }) => !this.settings.refusedLines.includes(Number(attributes['line']))))),
            'get-break': () => Option.some(this.#break({ engine }, this.settings.stopped ? this.frames : [])),
            'get-frame': ({ attributes }) => Option.fromUndefinedOr(this.frames[Number(attributes['frame'])]).pipe(Option.map(frameOf)),
            'set-frame': ({ attributes }) => {
                this.frame = Number(attributes['frame']);
                return Option.fromUndefinedOr(this.frames[this.frame]).pipe(Option.map(frameOf));
            },
            'get-properties': ({ attributes: { object = '' } }) => {
                const properties = this.settings.properties[object] ?? this.settings.properties[`${this.frame}:${object}`];
                const receiver = object === '' || object === '$.global' ? [element('value', { type: 'Object', name: 'this', readonly: 'true' }, `[receiver of frame ${this.frame}]`)] : [];
                return properties === undefined
                    ? refuse('Cannot resolve reference')
                    : Option.some(element('properties', { object, engine }, ...receiver, ...Record.collect(properties, (name, { type, value, readonly = false }) => element('property', { type, name, state: '', ...(readonly && { readonly: 'true' }) }, value))));
            },
            eval: (command) => {
                const source = Option.match(Xml.child(command, 'source'), { onNone: () => '', onSome: Xml.text });
                const { file } = command.attributes;
                return file === undefined ? answer(this.settings.evaluations[source]) : launch(command, source, file);
            },
            ...Record.fromIterableWith(['continue', 'break', 'halt', 'stepover', 'stepinto', 'stepout'], (name) => [name, resume]),
        };
    }

    // --- [CORE]

    readonly RegisterConnectionHandler = (handler: Handler) => {
        this.#handlers.add(handler);
    };
    readonly UnregisterConnectionHandler = (handler: Handler) => {
        this.#handlers.delete(handler);
        this.closed.resolve();
    };
    readonly ResolveApplicationSpecifier = (partial: string) =>
        Option.getOrThrowWith(
            Option.liftPredicate(this.specifier, (specifier) => specifier.startsWith(partial)),
            () => new Error(`Failed to resolve application specifier ${partial}. Code: 7.`),
        );
    readonly IsApplicationRunning = (specifier: string) => specifier === this.specifier && this.settings.running;
    readonly GetInstalledApplications = () => [
        { specifier: this.specifier, name: 'Adobe InDesign 2026' },
        { specifier: 'illustrator-30.064', name: 'Adobe Illustrator 2026' },
    ];
    readonly CheckSyntax = (_source: string, _path: string) => this.settings.syntaxError ?? null;
    readonly ConvertPathToUri = encodeURI;
    readonly ConvertUriToPath = decodeURI;
    readonly sendDebugRequest = async (_specifier: string, body: string) => {
        const command = Result.getOrThrow(Xml.parse(body));
        this.commands.push(command);
        const reply = await (this.#answers[command.name]?.(command) ?? refuse(`Unknown command ${command.name}`));
        return { reason: 3, message: { body: Option.match(reply, { onNone: () => '', onSome: print }) } };
    };

    // --- [NOTICES]

    emit(body: string, sender = `${this.specifier}#estk`) {
        this.#handlers.forEach((handler) => {
            handler.handleDebugProtocolMessage(1, { sender, body });
        });
    }
    stop({ engine = 'main', ...failure }: Partial<Thrown> & { readonly engine?: string } = {}) {
        this.frame = 0;
        this.emit(print(this.#break({ engine }, this.frames, ...(failure.error === undefined ? [] : [outcomeOf({ ...failure, error: failure.error })]))));
    }
    sent(...names: readonly string[]) {
        return this.commands.filter(({ name }) => names.includes(name)).map(({ name, attributes }) => ({ name, attributes: { ...attributes } }));
    }

    #flag({ attributes: { flags = '0' } }: Xml.Element) {
        this.flags = Number(flags) | (this.flags & ~0x4_03);
    }
    #break(attributes: Record.ReadonlyRecord<string, string>, frames: Settings['frames'], ...error: readonly Xml.Element[]) {
        return element('break', { flags: this.flags, ...attributes }, ...error, element('stack', {}, ...frames.map(({ name = '[top]' }) => element('frameinfo', {}, name))), ...frames.slice(0, 1).map(frameOf));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const shiftCharacters = (text: string, matched: RegExp, by: number) => text.replaceAll(matched, (character) => String.fromCodePoint(character.charCodeAt(0) + by));
const refuse = (reason: string) => Promise.reject<never>(new Error(`Error processing request: ${reason}`));
const element = (name: string, attributes: Record.ReadonlyRecord<string, string | number>, ...children: Xml.Element['children']): Xml.Element => ({
    name,
    attributes: Record.map(attributes, (value) => `${value}`),
    children: children.map((child) => (typeof child === 'string' ? shiftCharacters(child, /\p{Cc}/gv, PRIVATE) : child)),
});
const print = (root: Xml.Element) => shiftCharacters(Stream.fromIterable(Xml.toEvents(root)).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.runSync), /[\u{E000}-\u{E09F}]/gv, -PRIVATE);
const outcomeOf = (outcome: Value | Thrown) => ('error' in outcome ? element('error', { id: outcome.id ?? 1, file: outcome.file ?? '', line: outcome.line ?? 0 }, outcome.error) : element('value', { type: outcome.type }, outcome.value));
const frameOf = ({ file, line, type, name, source = '' }: Settings['frames'][number]) => element('frame', { file: encodeURI(file), line, type: type ?? 'script', ...(name !== undefined && { name }), engine: 'main' }, ...(type === undefined ? [element('source', {}, source)] : []));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeExtendScriptDebugger };
