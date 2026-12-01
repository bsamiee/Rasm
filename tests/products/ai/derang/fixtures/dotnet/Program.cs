namespace Derang.Fixture;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Program {
    private static void Main(string[] args) {
        string[] names = ["ada", "grace", "linus"];
        bool paced = args.Contains("--paced", StringComparer.Ordinal);
        if (paced)
            Console.WriteLine(Environment.ProcessId);
        for (int value = 0; !paced || Console.ReadLine() is not null; value++) {
            int following = value + names.Length;
            Console.WriteLine(following);
        }
    }
}
