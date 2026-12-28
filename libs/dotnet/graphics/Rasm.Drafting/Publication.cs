namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class StandardsBody {
    public static readonly StandardsBody Iso = new("International Organization for Standardization");
    public static readonly StandardsBody Asme = new("American Society of Mechanical Engineers");
    public static readonly StandardsBody Bsi = new("British Standards Institution");
    public static readonly StandardsBody Din = new("Deutsches Institut für Normung");
    public static readonly StandardsBody Jsa = new("Japanese Standards Association");
    public static readonly StandardsBody Nibs = new("National Institute of Building Sciences");
    public static readonly StandardsBody StandardsAustralia = new("Standards Australia");
    public static readonly StandardsBody AecUk = new("AEC (UK)");

    public string Name { get; }
}

public sealed record Publication(StandardsBody Body, string Designation, string Title) {
    public Seq<Publication> Adoptions { get; init; }
    public Option<Publication> Successor { get; init; }

    public Clause At(string number) => new(this, number);

    public Option<Publication> By(StandardsBody body) => Body == body ? this : Adoptions.Find(held => held.Body == body);

    public override string ToString() => Designation;

    // --- [LINES]

    public static readonly Publication Iso128Part20 = new(StandardsBody.Iso, "ISO 128-20:1996", "Basic conventions for lines") {
        Adoptions = [new(StandardsBody.Din, "DIN ISO 128-20:1997-12", "Linien, Grundregeln"), new(StandardsBody.Jsa, "JIS Z 8312:1999", "線の基本原則")],
        Successor = new Publication(StandardsBody.Iso, "ISO 128-2:2020", "Basic conventions for lines"),
    };
    public static readonly Publication Iso128Part23 = new(StandardsBody.Iso, "ISO 128-23:1999", "Lines on construction drawings") {
        Adoptions = [
            new(StandardsBody.Bsi, "BS ISO 128-23:1999", "Lines on construction drawings"),
            new(StandardsBody.Din, "DIN ISO 128-23:2000-03", "Linien in Zeichnungen des Bauwesens"),
        ],
        Successor = Iso128Part20.Successor,
    };
    public static readonly Publication Iso128Part24 = new(StandardsBody.Iso, "ISO 128-24:1999", "Lines on mechanical engineering drawings") {
        Adoptions = [new(StandardsBody.Din, "DIN ISO 128-24:1999-12", "Linien in Zeichnungen der mechanischen Technik")],
        Successor = Iso128Part20.Successor,
    };
    public static readonly Publication AsmeY14Part2 = new(StandardsBody.Asme, "ASME Y14.2-2008", "Line Conventions and Lettering");

    // --- [AREAS_IN_SECTION]

    public static readonly Publication DinIso128Part50 = new(StandardsBody.Din, "DIN ISO 128-50:2002-05", "Grundregeln für Flächen in Schnitten und Schnittansichten");
    public static readonly Publication Iso128Part50 = new(StandardsBody.Iso, "ISO 128-50:2001", "Basic conventions for representing areas on cuts and sections") {
        Adoptions = [DinIso128Part50],
        Successor = new Publication(StandardsBody.Iso, "ISO 128-3:2022", "Views, sections and cuts"),
    };
    public static readonly Publication As1100Part301 = new(StandardsBody.StandardsAustralia, "AS 1100.301-1985", "Architectural drawing");
    public static readonly Publication Iso11091 = new(StandardsBody.Iso, "ISO 11091:1994", "Construction drawings, landscape drawing practice");

    // --- [LETTERING_AND_DIMENSIONS]

    public static readonly Publication As1100Part101 = new(StandardsBody.StandardsAustralia, "AS 1100.101-1992", "Technical drawing, general principles");
    public static readonly Publication Iso3098 = new(StandardsBody.Iso, "ISO 3098-0:1997", "Lettering, general requirements") {
        Adoptions = [new(StandardsBody.Jsa, "JIS Z 8313-0:1998", "製図－文字－第0部：通則")],
        Successor = new Publication(StandardsBody.Iso, "ISO 3098-1:2015", "Lettering, general requirements") {
            Adoptions = [new(StandardsBody.Din, "DIN EN ISO 3098-1:2015-06", "Schriften, Grundregeln")],
        },
    };
    public static readonly Publication Iso129 = new(StandardsBody.Iso, "ISO 129-1:2004", "Indication of dimensions and tolerances, general principles") {
        Adoptions = [new(StandardsBody.Jsa, "JIS Z 8317-1:2008", "寸法及び公差の記入方法－第1部：一般原則")],
        Successor = new Publication(StandardsBody.Iso, "ISO 129-1:2018", "Presentation of dimensions and tolerances, general principles") {
            Adoptions = [new(StandardsBody.Din, "DIN EN ISO 129-1:2022-02", "Angabe von Maßen und Toleranzen, allgemeine Grundlagen")],
        },
    };
    public static readonly Publication AsmeY14Part5 = new(StandardsBody.Asme, "ASME Y14.5-2009", "Dimensioning and Tolerancing");

    // --- [SHEETS]

    public static readonly Publication Iso5455 = new(StandardsBody.Iso, "ISO 5455:1979", "Scales") {
        Adoptions = [new(StandardsBody.Jsa, "JIS Z 8314:1998", "製図－尺度")],
    };
    public static readonly Publication Iso5457 = new(StandardsBody.Iso, "ISO 5457:1999", "Sizes and layout of drawing sheets") {
        Adoptions = [
            new(StandardsBody.Bsi, "BS EN ISO 5457:1999", "Sizes and layout of drawing sheets"),
            new(StandardsBody.Din, "DIN EN ISO 5457:2017-10", "Formate und Gestaltung von Zeichnungsvordrucken"),
        ],
    };
    public static readonly Publication JisZ8311 = new(StandardsBody.Jsa, "JIS Z 8311:1998", "製図－製図用紙のサイズ及び図面の様式");
    public static readonly Publication AsmeY14Part1 = new(StandardsBody.Asme, "ASME Y14.1-2012", "Decimal Inch Drawing Sheet Size and Format") {
        Successor = new Publication(StandardsBody.Asme, "ASME Y14.1-2020", "Drawing Sheet Size and Format"),
    };
    public static readonly Publication Iso7200 = new(StandardsBody.Iso, "ISO 7200:2004", "Data fields in title blocks and document headers") {
        Adoptions = [
            new(StandardsBody.Bsi, "BS EN ISO 7200:2004", "Data fields in title blocks and document headers"),
            new(StandardsBody.Din, "DIN EN ISO 7200:2004-05", "Datenfelder in Schriftfeldern und Dokumentenstammdaten"),
        ],
    };
    public static readonly Publication AsmeY14Part35 = new(StandardsBody.Asme, "ASME Y14.35M-1997", "Revision of Engineering Drawings and Associated Documents");
    public static readonly Publication Ncs = new(StandardsBody.Nibs, "US National CAD Standard V5", "Uniform Drawing System and Plotting Guidelines");

    // --- [NAMES]

    public static readonly Publication Iso13567 = new(StandardsBody.Iso, "ISO 13567-2:1998", "Organization and naming of layers for CAD, concepts, format and codes") {
        Successor = new Publication(StandardsBody.Iso, "ISO 13567-2:2017", "Organization and naming of layers for CAD, concepts, format and codes"),
    };
    public static readonly Publication BsEnIso19650Part2 = new(StandardsBody.Bsi, "BS EN ISO 19650-2:2018", "Delivery phase of the assets, with the UK National Annex");
    public static readonly Publication AecUkLayers = new(StandardsBody.AecUk, "AEC (UK) Protocol for Layer Naming 4.1", "Layer naming after BS 1192 and Uniclass 2015");
}

public sealed record Clause(Publication Publication, string Number) {
    public override string ToString() => $"{Publication.Designation}, {Number}";
}
