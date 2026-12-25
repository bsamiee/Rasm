import { Array, Number, Option, Record, Schema } from 'effect';
import { replacedRange } from '#/text/replaced-range';
import { TokenText } from '#/text/token-text';

// --- [VALUES] --------------------------------------------------------------------------

const anchor = '\u2060';

const marked = 'data-token';

const fragment = 'data-token-text';

const deletion = /^delete(?<unit>Content|HardLine|SoftLine|Word)(?<direction>Backward|Forward)$/v;

const granularities: Readonly<Record<string, string>> = { Content: 'character', Word: 'word', SoftLine: 'lineboundary', HardLine: 'paragraphboundary' };

// --- [TYPES] ---------------------------------------------------------------------------

type Part = TokenText['parts'][number];

type Span = typeof TokenText.Span.Type;

const Marked = Schema.fromJsonString(TokenText.Token);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeSync(Marked);

const decode = Schema.decodeOption(Marked);

const bare = (node: Node): string => (node.textContent ?? '').replaceAll(anchor, '');

// --- [READING]

const contentOf = (node: Node, index: number, { length }: { readonly length: number }): readonly Part[] => {
    const token = node instanceof Element ? Option.flatMap(Option.fromNullOr(node.getAttribute(marked)), decode) : Option.none();
    const breaks = { BR: index < length - 1, DIV: index > 0, P: index > 0 }[node.nodeName] ?? false;
    return Option.match(token, { onSome: Array.of, onNone: () => [breaks ? '\n' : '', ...(node instanceof Text ? [bare(node)] : partsOf(node))] });
};

const partsOf = (parent: Node): readonly Part[] => Array.fromIterable(parent.childNodes).flatMap(contentOf);

const read = (parent: Node): TokenText => TokenText.of(...partsOf(parent));

const tokenAround = (node: Node): Option.Option<Element> => Option.fromNullishOr((node instanceof Element ? node : node.parentElement)?.closest(`[${marked}]`));

const offsetOf = (root: Element, container: Node, at: number, edge: 'start' | 'end'): number => {
    const range = root.ownerDocument.createRange();
    range.setStart(root, 0);
    Option.match(edge === 'start' ? tokenAround(container) : Option.none(), { onNone: () => range.setEnd(container, at), onSome: (token) => range.setEndBefore(token) });
    return read(range.cloneContents()).length;
};

const treeOf = (root: Element) => {
    const tree = root.getRootNode();
    return { shadowRoots: tree instanceof ShadowRoot ? [tree] : [] };
};

// --- [WRITING]

const drawLabel = (document: Document, token: typeof TokenText.Token.Type): Element => {
    const element = document.createElement('span');
    element.setAttribute(marked, encode(token));
    element.textContent = token.label;
    return element;
};

const drawToken = (document: Document, token: typeof TokenText.Token.Type): Element => {
    const { type, description = '', data = {} } = token;
    const element = drawLabel(document, token);
    const said = document.createElement('span');
    Record.toEntries({ ...Record.mapKeys(data, (key) => `data-${key}`), 'data-type': type, part: 'token', contenteditable: 'false', dir: 'auto' }).forEach(([name, value]) => element.setAttribute(name, value));
    said.style.cssText = 'position: absolute; inline-size: 1px; block-size: 1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap;';
    said.textContent = ` ${description}`;
    element.append(...(description === '' ? [] : [said]));
    return element;
};

const holds = (node: Node, part: Part): boolean => (typeof part === 'string' ? node instanceof Text && bare(node) === part.replaceAll(anchor, '') && (node.data.endsWith(anchor) || !part.endsWith(anchor)) : node instanceof Element && node.getAttribute(marked) === encode(part));

// --- [PLACES]

const placed = (root: Element) => {
    const nodes = Array.fromIterable(root.childNodes);
    const starts = Array.scan(nodes, 0, (start, node) => start + (node instanceof Text ? bare(node).length : 1));
    return Array.zip(nodes, starts);
};

const pointOf = (root: Element, offset: number): readonly [node: Node, at: number] =>
    Array.findFirst(placed(root), ([node, start]) => (node instanceof Text && offset - start <= bare(node).length ? Option.some([node, offset - start + (node.data.startsWith(anchor) ? 1 : 0)] as const) : Option.none())).pipe(Option.getOrElse(() => [root, root.childNodes.length] as const));

const boxOf = (root: Element, { start, end }: Span): DOMRect => {
    const range = root.ownerDocument.createRange();
    range.setStart(...pointOf(root, start));
    range.setEnd(...pointOf(root, end));
    return range.getBoundingClientRect();
};

const isPastLine = (node: Node, at: number): boolean => node instanceof Text && node.length > anchor.length && node.data.endsWith(anchor) && at === node.length;

const spanOf = (root: Element, range: AbstractRange | undefined): Option.Option<Span> =>
    range !== undefined && root.contains(range.startContainer) && root.contains(range.endContainer) ? Option.some({ start: offsetOf(root, range.startContainer, range.startOffset, range.collapsed ? 'end' : 'start'), end: offsetOf(root, range.endContainer, range.endOffset, 'end') }) : Option.none();

const reachOf = (root: Element, inputType: string): Option.Option<Span> => {
    const selection = root.ownerDocument.getSelection();
    const caret = selection?.getComposedRanges(treeOf(root))[0];
    const { unit = '', direction = '' } = deletion.exec(inputType)?.groups ?? {};
    return Option.fromNullishOr(caret?.collapsed === true && direction !== '' ? caret : null).pipe(
        Option.flatMap(({ startContainer, startOffset }) => {
            selection?.modify('extend', direction.toLowerCase(), granularities[unit]);
            const reached = Editable.selectionOf(root).span;
            selection?.collapse(startContainer, startOffset);
            return reached;
        }),
    );
};

const Editable = {
    boxOf,
    read,
    targetOf: (root: Element, event: InputEvent): Option.Option<Span> => Option.orElse(spanOf(root, event.getTargetRanges()[0]), () => reachOf(root, event.inputType)),
    toHtml: ({ parts }: TokenText): string => {
        const element = document.createElement('span');
        element.setAttribute(fragment, '');
        element.style.whiteSpace = 'pre-wrap';
        element.append(...parts.map((part) => (typeof part === 'string' ? part : drawLabel(document, part))));
        return element.outerHTML;
    },
    fromHtml: (html: string): Option.Option<TokenText> => Option.map(Option.fromNullOr(new DOMParser().parseFromString(html, 'text/html').querySelector(`[${fragment}]`)), read),
    selectionOf: (root: Element): { readonly span: Option.Option<Span>; readonly splits: boolean; readonly backward: boolean } => {
        const selection = root.ownerDocument.getSelection();
        const range = selection?.getComposedRanges(treeOf(root))[0];
        const ends =
            range === undefined
                ? []
                : ([
                      [range.startContainer, range.startOffset],
                      [range.endContainer, range.endOffset],
                  ] as const);
        return { span: spanOf(root, range), splits: ends.some(([container, at]) => Option.isSome(tokenAround(container)) || isPastLine(container, at)), backward: selection?.direction === 'backward' };
    },
    offsetAt: (root: Element, x: number, y: number): Option.Option<number> =>
        Option.fromNullOr(root.ownerDocument.caretPositionFromPoint(x, y, treeOf(root))).pipe(
            Option.filter(({ offsetNode }) => root.contains(offsetNode)),
            Option.map(({ offsetNode, offset }) => offsetOf(root, offsetNode, offset, 'end')),
        ),
    render: (root: Element, { parts, tokens }: TokenText): boolean => {
        const nodes = Array.fromIterable(root.childNodes);
        const wanted = parts.map((part, index) => (typeof part === 'string' && ((part === '' && tokens.length > 0) || (part.endsWith('\n') && index === parts.length - 1)) ? `${part}${anchor}` : part)).filter((part) => part !== '');
        const { start, end, until } = replacedRange(nodes.length, wanted.length, (at, shift, length) => Array.zip(nodes.slice(at, at + length), wanted.slice(at + shift, at + shift + length)).every(([node, part]) => holds(node, part)));
        const place = root.ownerDocument.createRange();
        const drawn = root.ownerDocument.createDocumentFragment();
        drawn.append(...wanted.slice(start, until).map((part) => (typeof part === 'string' ? part : drawToken(root.ownerDocument, part))));
        place.setStart(root, start);
        place.setEnd(root, end);
        place.deleteContents();
        place.insertNode(drawn);
        return end > start || until > start;
    },
    mark: (root: Element, { start, end }: Span): void => {
        placed(root).forEach(([node, at]) => {
            (node instanceof Element ? node : undefined)?.toggleAttribute('data-selected', at >= start && at < end);
        });
    },
    select: (root: Element, [from, to]: readonly [from: number, to: number]): void => {
        root.ownerDocument.getSelection()?.setBaseAndExtent(...pointOf(root, from), ...pointOf(root, to));
        const box = root.getBoundingClientRect();
        const caret = boxOf(root, { start: to, end: to });
        const beyond = (low: 'left' | 'top', high: 'right' | 'bottom') => Number.max(0, caret[high] - box[high]) + Number.min(0, caret[low] - box[low]);
        root.scrollBy(caret.height === 0 ? {} : { left: beyond('left', 'right'), top: beyond('top', 'bottom') });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editable };
