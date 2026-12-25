import { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { DisplayList, PageBox, PDFObject, PDFPage, Rotate } from 'mupdf';
import type { PdfDocument } from '#/document';
import { Mupdf } from '#/engines/mupdf';
import { PdfError } from '#/errors';
import { PdfObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

type Access = Parameters<Parameters<PdfDocument['use']>[1]>;

const Boundary = Schema.Literals(Struct.keys({ MediaBox: true, CropBox: true, BleedBox: true, TrimBox: true, ArtBox: true } as const satisfies Record<PageBox, true>));

const Rotation = Schema.Literals([0, 90, 180, 270]);

class Page {
    static readonly Boundary = Boundary;
    static readonly Rotation = Rotation;

    readonly document: PdfDocument;
    readonly #locate: () => number;
    readonly #load: () => PDFPage;
    readonly #recording: DisplayList | undefined;

    constructor(document: PdfDocument, locate: () => number, load: () => PDFPage, recording?: DisplayList) {
        this.document = document;
        this.#locate = locate;
        this.#load = load;
        this.#recording = recording;
    }

    use<A>(run: (page: PDFPage, ...access: readonly [...Access, content: PDFPage | DisplayList]) => A, reason?: PdfError['reason']): Effect.Effect<A, PdfError> {
        return Effect.suspend(() => {
            const { index } = this;
            return index < 0 ? PdfError.of({ _tag: 'Missing' }, 'page taken out of its document') : this.document.use(`page ${index + 1}`, (...access) => run(this.#load(), ...access, this.#recording ?? this.#load()), reason);
        });
    }

    get index(): number {
        return this.#locate();
    }

    // --- [GEOMETRY]

    get boundaries(): Record<PageBox, Box> {
        return Record.fromIterableWith(Boundary.literals, (boundary) => [boundary, Box.fromTuple(this.#load().getBounds(boundary))]);
    }

    get declaredBoundaries(): ReadonlySet<PageBox> {
        return new Set(Boundary.literals.filter((boundary) => !this.#load().getObject().getInheritable(boundary).isNull()));
    }

    get transform(): Transform {
        return Transform.fromTuple(this.#load().getTransform());
    }

    get user(): Transform {
        return Option.getOrElse(this.transform.inverse(), () => Transform.identity);
    }

    get rotation(): typeof Rotation.Type {
        const rotation = this.#load().getObject().getInheritable('Rotate').asNumber();
        return Rotation.literals.find((angle) => (rotation - angle) % 360 === 0) ?? 0;
    }

    get label(): string {
        return this.#load().getLabel();
    }

    rotate(angle: Exclude<Rotate, 0>): Effect.Effect<void, PdfError> {
        return this.use((page) => {
            page.getObject().put('Rotate', (this.rotation + angle) % 360);
        });
    }

    setBoundaries(boundaries: Partial<Readonly<Record<PageBox, Box>>>): Effect.Effect<void, PdfError> {
        return this.use((page) =>
            PdfObject.put(
                page.getObject(),
                Record.map<string, Box, unknown>(boundaries, (box) => box.transform(this.user).toTuple()),
            ),
        );
    }

    // --- [CONTENT]

    get svg(): Effect.Effect<string, PdfError> {
        return this.use((_page, _pdf, library, own, content) => Mupdf.write('svg', [content], {}, library, own));
    }

    paint(content: (register: (category: 'ColorSpace' | 'ExtGState' | 'Font' | 'Pattern' | 'Properties' | 'Shading' | 'XObject', resource: PDFObject | number) => string, ...access: Access) => string, { behind = false }: { readonly behind?: boolean } = {}): Effect.Effect<void, PdfError> {
        return this.use((page, pdf, library, own) => {
            const owner = page.getObject();
            const operators = content(
                (category, reference) => {
                    const resource = Predicate.isNumber(reference) ? pdf.newIndirect(reference) : reference;
                    const resources = PdfObject.dictionary(PdfObject.dictionary(owner, 'Resources'), category);
                    const entries = PdfObject.entries(resources);
                    const name = Array.findFirst(entries, ([, value]) => PdfObject.isSame(value, resource)).pipe(
                        Option.map(([key]) => key),
                        Option.getOrElse(() =>
                            Array.getUnsafe(
                                Array.difference(
                                    Array.makeBy(entries.length + 1, (suffix) => `${category}${suffix}`),
                                    entries.map(([key]) => key),
                                ),
                                0,
                            ),
                        ),
                    );
                    resources.put(name, resource);
                    return name;
                },
                pdf,
                library,
                own,
            );
            const existing = PdfObject.items(owner.get('Contents'));
            owner.put('Contents', behind ? [pdf.addStream(`q\n${operators}\nQ\n`, {}), ...existing] : [pdf.addStream('q\n', {}), ...existing, pdf.addStream(`\nQ\nq\n${operators}\nQ\n`, {})]);
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Page };
