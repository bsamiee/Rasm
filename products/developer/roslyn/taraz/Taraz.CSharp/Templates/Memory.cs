#nullable enable
namespace Taraz.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MemoryTemplates {
    [Rule("TNET0503")]
    internal static Template[] Fill<T>() => [
        new((Span<T> span, T value) => span.Fill(value),
            (Span<T> span, T value) => {
                for (int index = 0; index < span.Length; index++) span[index] = value;
            },
            (Span<T> span, T value) => {
                for (int index = 0; index != span.Length; index++) span[index] = value;
            },
            (Span<T> span, T value) => {
                for (int index = span.Length - 1; index >= 0; index--) span[index] = value;
            },
            (Span<T> span, T value) => {
                foreach (ref T item in span) item = value;
            }),
        new((T[] array, T value) => Array.Fill(array, value),
            (T[] array, T value) => {
                for (int index = 0; index < array.Length; index++) array[index] = value;
            },
            (T[] array, T value) => {
                for (int index = 0; index != array.Length; index++) array[index] = value;
            },
            (T[] array, T value) => {
                for (int index = array.Length - 1; index >= 0; index--) array[index] = value;
            }),
    ];
}
