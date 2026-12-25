import type Anser from 'anser';
import { Array, Chunk, Match, Number, Option, String, Struct } from 'effect';
import { Markdown } from 'effect/ui/html';
import type { CodeLine } from '#/code/line';

// --- [VALUES] --------------------------------------------------------------------------

const cubeLevels = [0, 95, 135, 175, 215, 255];

const defaultColors: Readonly<Record<string, string>> = {
    black: 'var(--color-secondary)',
    red: 'var(--color-danger-text)',
    green: 'var(--color-success-text)',
    yellow: 'var(--color-warning-text)',
    blue: 'oklch(from var(--color-accent-text) l c calc(h + 230))',
    magenta: 'oklch(from var(--color-accent-text) l c calc(h + 280))',
    cyan: 'oklch(from var(--color-accent-text) l c calc(h + 160))',
    white: 'var(--color-neutral-text)',
};

// --- [TYPES] ---------------------------------------------------------------------------

type Token = (typeof CodeLine.Type)[number];

type Style = { readonly fg: string | null; readonly bg: string | null; readonly fg_truecolor: string | null; readonly bg_truecolor: string | null; readonly decorations: readonly string[]; readonly link: string };

type Cursor = { readonly line: Chunk.Chunk<Token>; readonly length: number; readonly column: number; readonly style: Style };

type Step = (cursor: Cursor) => Cursor;

const defaultStyle: Style = { fg: null, bg: null, fg_truecolor: null, bg_truecolor: null, decorations: [], link: '' };

// --- [COLORS] --------------------------------------------------------------------------

const toCssColor = (name: string, direct: string | null): string =>
    Match.value(name).pipe(
        Match.when('ansi-truecolor', () => `rgb(${direct ?? ''})`),
        Match.when(String.startsWith('ansi-palette-'), (palette) => {
            const cube = globalThis.Number(palette.slice('ansi-palette-'.length)) - 16;
            const grey = 8 + 10 * (cube - 216);
            return `rgb(${(cube < 216 ? [Math.floor(cube / 36), Math.floor(cube / 6) % 6, cube % 6].map((level) => cubeLevels[level]) : [grey, grey, grey]).join(', ')})`;
        }),
        Match.orElse((className) => `var(--${className}, ${defaultColors[className.replace(/^ansi-(?:bright-)?/v, '')] ?? 'inherit'})`),
    );

const createToken = (text: string, { fg, bg, fg_truecolor, bg_truecolor, decorations, link }: Style): Token => {
    const textColor = fg === null ? undefined : toCssColor(fg, fg_truecolor);
    const fillColor = bg === null ? undefined : toCssColor(bg, bg_truecolor);
    const isReversed = decorations.includes('reverse');
    const color = isReversed ? (fillColor ?? 'var(--code-background)') : textColor;
    const background = isReversed ? (textColor ?? 'var(--code-foreground)') : fillColor;
    const tokenStyle = { ...(color !== undefined && { color }), ...(background !== undefined && { background }), ...(decorations.length > 0 && { decorations: decorations.join(' ') }), ...(URL.canParse(link) && Markdown.isAllowedUrl(link) && { href: link }) };
    return Struct.keys(tokenStyle).length === 0 ? [text] : [text, tokenStyle];
};

// --- [CURSOR] --------------------------------------------------------------------------

const sliceTokens = (line: Iterable<Token>, from: number, to: number): readonly Token[] => Array.mapAccum(line, 0, (offset, [text, ...tokenStyle]): readonly [number, Token] => [offset + text.length, [text.slice(Math.max(0, from - offset), Math.max(0, to - offset)), ...tokenStyle]])[1].filter(([text]) => text !== '');

const createBlank = (width: number): readonly Token[] => (width > 0 ? [[' '.repeat(width)]] : []);

const write =
    (input: string): Step =>
    (cursor) => {
        const { line, length, column, style } = cursor;
        const text = input.replaceAll(/[\p{Cc}--\t]/gv, '');
        const end = column + text.length;
        const token = createToken(text, style);
        return text === '' ? cursor : { line: column === length ? Chunk.append(line, token) : Chunk.fromIterable([...sliceTokens(line, 0, column), ...createBlank(column - length), token, ...sliceTokens(line, end, length)]), length: Math.max(length, end), column: end, style };
    };

const move =
    (to: (column: number) => number): Step =>
    ({ column, ...cursor }) => ({ ...cursor, column: Math.max(0, to(column)) });

const writeText = (input: string): readonly Step[] => input.split('\r').flatMap((segment, passes) => [...(passes === 0 ? [] : [move(() => 0)]), ...segment.split('\u0008').flatMap((piece, backs) => [...(backs === 0 ? [] : [move(Number.decrement)]), write(piece)])]);

const eraseCommands: Readonly<Record<string, Step>> = {
    '': ({ line, length, column, style }) => ({ line: Chunk.fromIterable(sliceTokens(line, 0, column)), length: Math.min(length, column), column, style }),
    1: ({ line, length, column, style }) => ({ line: Chunk.fromIterable([...createBlank(Math.min(length, column + 1)), ...sliceTokens(line, column + 1, length)]), length, column, style }),
    2: ({ column, style }) => ({ line: Chunk.empty(), length: 0, column, style }),
};

const parseCount = (parameters: string): number =>
    Math.max(
        1,
        Option.getOrElse(Number.parse(parameters), () => 1),
    );

const controlCommands: Readonly<Record<string, (parameters: string, applyStyle: (codes: string) => Step) => Step | undefined>> = {
    m: (codes, applyStyle) => applyStyle(codes),
    K: (parameters) => eraseCommands[parameters.replace(/^0+$/v, '')],
    C: (parameters) => move((column) => column + parseCount(parameters)),
    D: (parameters) => move((column) => column - parseCount(parameters)),
    G: (parameters) => move(() => parseCount(parameters) - 1),
};

const openLink = (command: string): readonly Step[] => {
    const link = /^8;[^;]*;(?<href>.*)$/v.exec(command)?.groups?.['href'];
    return link === undefined ? [] : [({ style, ...cursor }) => ({ ...cursor, style: { ...style, link } })];
};

const readSequence = (segment: string, applyStyle: (codes: string) => Step): readonly Step[] =>
    Match.value(segment).pipe(
        Match.when(String.startsWith('['), (control) => {
            const [sequence = ''] = /^\[[0-?]*[ -\/]*[@-~]?/v.exec(control) ?? [];
            return [...Array.fromNullishOr(controlCommands[sequence.slice(-1)]?.(sequence.slice(1, -1), applyStyle)), ...writeText(control.slice(sequence.length))];
        }),
        Match.when(String.startsWith(']'), (system) => {
            const [command = '', ...rest] = system.slice(1).split('\u0007');
            return [...openLink(command), ...writeText(rest.join(''))];
        }),
        Match.when(
            (control) => /^[PX^_]/v.test(control),
            (): readonly Step[] => [],
        ),
        Match.orElse((sequence) => writeText(sequence.replace(/^[ -\/]*[0-~]/v, ''))),
    );

const renderLine = (input: string, from: Style, applyStyle: (codes: string) => Step): Cursor => {
    const [first = '', ...segments] = input.split('\u001B');
    return [...writeText(first), ...segments.flatMap((segment) => readSequence(segment, applyStyle))].reduce<Cursor>((cursor, step) => step(cursor), { line: Chunk.empty(), length: 0, column: 0, style: from });
};

// --- [CODES] ---------------------------------------------------------------------------

const normalizeStyleCodes = (codes: string): string =>
    codes
        .replaceAll(/(?<=^|;)58(?:[:;]2(?:[:;]\d*){3,4}|[:;]5[:;]\d*)/gv, '10')
        .replaceAll(/(?<ground>[34]8):2(?::\d*)?:(?<rgb>\d+:\d+:\d+)/gv, (_, target: string, rgb: string) => `${target};2;${rgb.replaceAll(':', ';')}`)
        .replaceAll(/(?<ground>[34]8):5:/gv, '$<ground>;5;')
        .replaceAll('4:0', '24')
        .replaceAll(/:\d*/gv, '');

const Ansi = {
    initialStyle: defaultStyle,
    toPlainText: (input: string): string => Chunk.map(renderLine(input, defaultStyle, () => (cursor) => cursor).line, ([content]) => content).pipe(Chunk.join('')),
    createReader: (Reader: typeof Anser) => (input: string, from: Style) => {
        const applyStyle =
            (codes: string): Step =>
            ({ style, ...cursor }) => {
                const { fg, bg, fg_truecolor, bg_truecolor, decorations } = Object.assign(new Reader(), style, { decorations: [...style.decorations] }).processChunkJson(`${normalizeStyleCodes(codes)}m`, { json: true, use_classes: true }, true);
                return { ...cursor, style: { fg, bg, fg_truecolor, bg_truecolor, decorations: [...decorations], link: style.link } };
            };
        const { line, style } = renderLine(input, from, applyStyle);
        return { startState: from, line: Chunk.toReadonlyArray(line), endState: style };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ansi };
