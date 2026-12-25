import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Array, Match, Option, Record, Schema } from 'effect';
import type { Html } from 'effect/ui/html';
import type { IconNode } from 'lucide';
import { decorate } from '#/decorate';

// --- [VALUES] --------------------------------------------------------------------------

const lineAttributes = { viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': '2', 'stroke-linecap': 'round', 'stroke-linejoin': 'round' } as const;

const mediaType = /^(?<family>[^\s\/;]+)\/(?:[^\s+;]*\+)?(?<subtype>[^\s+;]+)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Mask = Schema.TaggedStruct('Mask', { url: Schema.String });

interface Folder<A> {
    readonly collapsed: A;
    readonly expanded: A;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSpriteSymbol = Schema.is(SpriteSymbol);

const isMask = Schema.is(Mask);

const getBroaderTypes = (type: string): readonly string[] => {
    const { family = '', subtype = '' } = mediaType.exec(type)?.groups ?? {};
    return [type, `${family}/*+${subtype}`, `${family}/${subtype}`, `${family}/*`, `application/${subtype}`];
};

const Icon = Object.assign(
    <Msg>(h: Html.H<Msg>, source: IconNode | SpriteSymbol | typeof Mask.Type, { label, directional = false }: { readonly label?: string | undefined; readonly directional?: boolean | undefined } = {}) => {
        const accessibility = { 'data-directional': directional ? '' : undefined, ...(label === undefined ? ({ 'aria-hidden': 'true' } as const) : ({ role: 'img', 'aria-label': label } as const)) };
        return Match.value(source).pipe(
            Match.when(isSpriteSymbol, ({ viewBox, href }) =>
                decorate(h.svg, 'icon')
                    .attrs({ ...accessibility, viewBox: viewBox.join(' ') })
                    .children(h.use.attr('href', href)),
            ),
            Match.when(isMask, ({ url }) =>
                decorate(h.span, 'icon')
                    .attrs(accessibility)
                    .style({ maskImage: `url("${url.replaceAll(/[\n\f\r"\\]/gv, (character) => encodeURIComponent(character))}")` }),
            ),
            Match.orElse((nodes) =>
                decorate(h.svg, 'icon')
                    .attrs({ ...lineAttributes, ...accessibility })
                    .children(nodes.map(([tag, attributes]) => h.el(tag).attrs(Record.map(attributes, (value) => value?.toString())))),
            ),
        );
    },
    {
        Mask,
        forFiles: <A>({
            fileNames = {},
            fileExtensions = {},
            mimeTypes = {},
            folderNames = {},
            folder,
            file,
        }: {
            readonly fileNames?: Record.ReadonlyRecord<string, A>;
            readonly fileExtensions?: Record.ReadonlyRecord<string, A>;
            readonly mimeTypes?: Record.ReadonlyRecord<string, A>;
            readonly folderNames?: Record.ReadonlyRecord<string, Folder<A>>;
            readonly folder: Folder<A>;
            readonly file: A;
        }) => {
            const findIcon = (icons: Record.ReadonlyRecord<string, A>, keys: readonly string[]) => Array.findFirst(keys, (key) => Record.get(icons, key));
            return ({ name, type, folder: folderState }: { readonly name: string; readonly type?: string | undefined; readonly folder?: keyof Folder<A> | undefined }): A => {
                const segments = name.toLowerCase().split('.');
                const suffixes = segments.slice(1).map((_, index) => segments.slice(index + 1).join('.'));
                return folderState === undefined
                    ? findIcon(fileNames, [name]).pipe(
                          Option.orElse(() => findIcon(fileExtensions, suffixes)),
                          Option.orElse(() => findIcon(mimeTypes, Array.fromNullishOr(type?.toLowerCase().split(';')[0]?.trim()).flatMap(getBroaderTypes))),
                          Option.getOrElse(() => file),
                      )
                    : Option.getOrElse(Record.get(folderNames, name), () => folder)[folderState];
            };
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
