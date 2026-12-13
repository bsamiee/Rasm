using System.Globalization;
using SuperLinq;

namespace Derang.Fixture;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {
    private static void Main(string[] args) {
        string[] names = ["ada", "grace", "linus"];
        bool paced = args.Contains("--paced", StringComparer.Ordinal);
        Console.Write(paced ? string.Create(CultureInfo.InvariantCulture, $"{Environment.ProcessId}{Environment.NewLine}") : string.Empty);
        Enumerable.InfiniteSequence(0, 1).TakeWhile(_ => !paced || Console.ReadLine() is not null).ForEach(value => {
            int following = value + names.Length;
            Console.WriteLine(following);
        });
    }
}
