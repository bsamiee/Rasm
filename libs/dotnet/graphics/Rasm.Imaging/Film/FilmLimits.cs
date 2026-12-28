using Rasm.Editing.Properties;

namespace Rasm.Imaging.Film;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilmLimits {
    internal static Fin<T> Admitted<T>(T state) where T : notnull
        => Property.Derived<T>().Choose(control => control.Number(state).Bind(number => control.Measure(state).Bind(scale => scale.Nearest(number).Refusal))).Head
            .Match<Fin<T>>(Some: error => Fault.Of(ImagingReason.Range, state, inner: error), None: () => state);
}
