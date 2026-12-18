namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class TemplateRule() : TemplateSource(
    Descriptors.s_indexedIter, Descriptors.s_clockProjection, Descriptors.s_degreesToRadians, Descriptors.s_radiansToDegrees, Descriptors.s_fill,
    Descriptors.s_saturatingConversion);
