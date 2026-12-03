using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RuntimeBindingTests : CSharpCodeFixVerifier<RuntimeBindingAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsMembersAndTypesBoundByStringAndIgnoresOverloadsTakingAReflectedMember() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq.Expressions;
        using System.Reflection;
        using System.Runtime.Remoting;

        internal static class Bound {
            internal static Expression Named(Expression target) => {|RASM3108:Expression.Property(target, "Length")|};
            internal static Expression Reflected(Expression target, PropertyInfo property) => Expression.Property(target, property);
            internal static object? Invoked(Type type, object target) => {|RASM3108:type.InvokeMember("Run", BindingFlags.InvokeMethod, null, target, null)|};
            internal static Func<string, string, ObjectHandle?> Created => {|RASM3108:Activator.CreateInstance|};
            internal static object? Made(Type type) => Activator.CreateInstance(type, nonPublic: true);
            internal static string Mentioned => nameof(Type.InvokeMember);
        }
        """);
}
