using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.ResourceRelease;

public sealed class UnownedTemporaryTests : CodeFixVerifier<UnownedTemporaryRule, CSharpCodeFix, CSharpCodeFixTest<UnownedTemporaryRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AReceiverNeedsAnOwnerUntilTheReadFinishes() => VerifyAnalyzerAsync(
        """
        using System;
        using System.IO;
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
            internal static Func<Task<string>> Leaked(string path) => () => {|TRZ3046:new StreamReader(path)|}.ReadToEndAsync();
            internal static Func<Task<string>> Complete(string path) => async () => {
                using StreamReader reader = new(path);
                return await reader.ReadToEndAsync();
            };
            internal static Action<string> Release() => path => new StreamReader(path).Dispose();
            internal static Func<StreamReader> Opened(string path) => () => new StreamReader(path);
        }
        """);
}
