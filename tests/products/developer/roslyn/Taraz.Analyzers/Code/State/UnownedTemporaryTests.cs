using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.State;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnownedTemporaryTests : CSharpAnalyzerVerifier<UnownedTemporaryRule> {
    [Fact]
    public Task RequiresAnOwnerInsideLambdas() => VerifyAnalyzerAsync(
        """
        using System;
        using System.IO;
        using System.Net.Http;
        using System.Text;
        using System.Threading.Tasks;

        internal static class Files {
            internal static Func<string> Text(string path) => () => {|TRZ3046:new StreamReader(path)|}.ReadToEnd();
            internal static Func<long> Length(string path) => () => {|TRZ3046:new FileStream(path, FileMode.Open)|}.Length;

            internal static Func<string> Held(string path) => () => {
                using StreamReader reader = new(path);
                return reader.ReadToEnd();
            };

            internal static Func<byte[]> Copied(byte[] bytes) => () => new MemoryStream(bytes).ToArray();
            internal static Func<string> Joined() => () => new StringWriter(new StringBuilder()).ToString();
            internal static Func<Task<string>> Fetched(Uri source) => () => new HttpClient().GetStringAsync(source);
            internal static Func<StreamReader> Opened(string path) => () => new StreamReader(path);
        }
        """);
}
