using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RuntimeBindingTests : CSharpAnalyzerVerifier<RuntimeBindingAnalyzer> {
    [Fact]
    public Task ReportsAllStringBoundRuntimeBindingsWithRemediesAndIgnoresReflectedOverloadsAndNameof() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Linq.Expressions;
        using System.Reflection;
        using System.Runtime.Remoting;

        internal static class Bound {
            internal static Expression CallNamed(Expression target) => {|#0:Expression.Call(target, "ToString", null)|};
            internal static Expression FieldNamed(Expression target) => {|#1:Expression.Field(target, "Value")|};
            internal static Expression PropertyNamed(Expression target) => {|#2:Expression.Property(target, "Length")|};
            internal static Expression MemberNamed(Expression target) => {|#3:Expression.PropertyOrField(target, "Length")|};
            internal static Delegate BoundDelegate(object target) => {|#4:Delegate.CreateDelegate(typeof(Action), target, "Run")|};
            internal static Func<string, string, ObjectHandle?> Created => {|#5:Activator.CreateInstance|};
            internal static ObjectHandle? CreatedFrom() => {|#6:Activator.CreateInstanceFrom("asm.dll", "Type")|};
            internal static ObjectHandle? DomainCreated() => {|#7:AppDomain.CurrentDomain.CreateInstance("asm", "Type")|};
            internal static object? DomainUnwrapped() => {|#8:AppDomain.CurrentDomain.CreateInstanceAndUnwrap("asm", "Type")|};
            internal static ObjectHandle? DomainFrom() => {|#9:AppDomain.CurrentDomain.CreateInstanceFrom("asm.dll", "Type")|};
            internal static object? DomainFromUnwrapped() => {|#10:AppDomain.CurrentDomain.CreateInstanceFromAndUnwrap("asm.dll", "Type")|};
            internal static object? Invoked(Type type, object target) => {|#11:type.InvokeMember("Run", BindingFlags.InvokeMethod, null, target, null)|};

            internal static Expression ReflectedCall(Expression target, MethodInfo method) => Expression.Call(target, method);
            internal static Expression ReflectedField(Expression target, FieldInfo field) => Expression.Field(target, field);
            internal static Expression ReflectedProperty(Expression target, PropertyInfo property) => Expression.Property(target, property);
            internal static Delegate ReflectedDelegate(MethodInfo method) => Delegate.CreateDelegate(typeof(Action), method);
            internal static object? Made(Type type) => Activator.CreateInstance(type, nonPublic: true);
            internal static string Mentioned => nameof(Type.InvokeMember);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("""Expression.Call(target, "ToString", null)""", "name it through an expression lambda or a `MethodInfo`, `PropertyInfo`, or `FieldInfo` overload"),
        Diagnostic().WithLocation(1).WithArguments("""Expression.Field(target, "Value")""", "name it through an expression lambda or a `MethodInfo`, `PropertyInfo`, or `FieldInfo` overload"),
        Diagnostic().WithLocation(2).WithArguments("""Expression.Property(target, "Length")""", "name it through an expression lambda or a `MethodInfo`, `PropertyInfo`, or `FieldInfo` overload"),
        Diagnostic().WithLocation(3).WithArguments("""Expression.PropertyOrField(target, "Length")""", "name it through an expression lambda or a `MethodInfo`, `PropertyInfo`, or `FieldInfo` overload"),
        Diagnostic().WithLocation(4).WithArguments("""Delegate.CreateDelegate(typeof(Action), target, "Run")""", "convert a method group or call `CreateDelegate(Type, MethodInfo)`"),
        Diagnostic().WithLocation(5).WithArguments("Activator.CreateInstance", "call a declared factory or public constructor"),
        Diagnostic().WithLocation(6).WithArguments("""Activator.CreateInstanceFrom("asm.dll", "Type")""", "call a declared factory or public constructor"),
        Diagnostic().WithLocation(7).WithArguments("""AppDomain.CurrentDomain.CreateInstance("asm", "Type")""", "construct through `new`"),
        Diagnostic().WithLocation(8).WithArguments("""AppDomain.CurrentDomain.CreateInstanceAndUnwrap("asm", "Type")""", "construct through `new`"),
        Diagnostic().WithLocation(9).WithArguments("""AppDomain.CurrentDomain.CreateInstanceFrom("asm.dll", "Type")""", "construct through `new`"),
        Diagnostic().WithLocation(10).WithArguments("""AppDomain.CurrentDomain.CreateInstanceFromAndUnwrap("asm.dll", "Type")""", "construct through `new`"),
        Diagnostic().WithLocation(11).WithArguments("""type.InvokeMember("Run", BindingFlags.InvokeMethod, null, target, null)""", "call it directly"));
}
