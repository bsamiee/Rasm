#nullable enable
namespace Taraz.Analyzers.Templates;

internal static class MemoryTemplates {
    /// <summary>`Fill` writes one value to every element in vector lanes, where a loop stores one element at a time behind a bounds check.</summary>
    [Rule("TRZ3126")]
    internal static Template[] Fill<T>() => [
        new((Span<T> span, T value) => span.Fill(value),
            (Span<T> span, T value) => {
                for (int index = 0; index < span.Length; index++) span[index] = value;
            },
            (Span<T> span, T value) => {
                foreach (ref T item in span) item = value;
            }),
        new((T[] array, T value) => System.Array.Fill(array, value),
            (T[] array, T value) => {
                for (int index = 0; index < array.Length; index++) array[index] = value;
            }),
    ];
}
