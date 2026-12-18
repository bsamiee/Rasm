using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

public sealed class QuantityProjectionTests : CodeFixVerifier<IntermediateValueRule, CSharpCodeFix, CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AReadOfOnlyTheMagnitudeKeepsTheSelectedUnitAndConverter()
        => VerifyCodeFixAsync(
            """
        using UnitsNet;
        using UnitsNet.Units;

        internal static class Survey {
            internal static QuantityValue Width(Length length, LengthUnit unit) =>
                {|TRZ3055:length.ToUnit(unit).Value|};

            internal static QuantityValue Distance(Length length, UnitSystem system) =>
                {|TRZ3055:length.ToUnit(system).Value|};

            internal static QuantityValue TemperatureIn(UnitConverter converter, Temperature measure, TemperatureUnit unit) =>
                {|TRZ3055:converter.ConvertToUnit(measure, unit).Value|};

            internal static QuantityValue Custom(UnitConverter converter, Angle angle, AngleUnit unit) =>
                {|TRZ3055:angle.ToUnit(unit, converter).Value|};
        }
        """,
            """
        using UnitsNet;
        using UnitsNet.Units;

        internal static class Survey {
            internal static QuantityValue Width(Length length, LengthUnit unit) =>
                length.As(unit);

            internal static QuantityValue Distance(Length length, UnitSystem system) =>
                length.As(system);

            internal static QuantityValue TemperatureIn(UnitConverter converter, Temperature measure, TemperatureUnit unit) =>
                converter.ConvertValue(measure, unit);

            internal static QuantityValue Custom(UnitConverter converter, Angle angle, AngleUnit unit) =>
                angle.As(unit, converter);
        }
        """);

    [Fact]
    public Task KeepsQuantitiesAndUnprovenConstruction()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Runtime.CompilerServices;
        using UnitsNet;
        using UnitsNet.Units;

        internal static class Survey {
            internal static string Caption(Length length, LengthUnit unit) => Describe(length.ToUnit(unit).Value);
            private static string Describe(QuantityValue value, [CallerArgumentExpression(nameof(value))] string text = "") => text;

            internal static Length Quantity(Length length, LengthUnit unit) => length.ToUnit(unit);
            internal static LengthUnit Unit(Length length, LengthUnit unit) => length.ToUnit(unit).Unit;
            internal static (QuantityValue, LengthUnit) Tagged(Length length, LengthUnit unit) {
                Length converted = length.ToUnit(unit);
                return (converted.Value, converted.Unit);
            }
            internal static QuantityValue Of(Area area, AreaUnit unit) => area.ToUnit(unit).SquareMeters;
            internal static QuantityValue Boxed(UnitConverter converter, Length length, UnitKey unit) => converter.ConvertTo(length, unit).Value;
            internal static QuantityValue Derived(Quantities converter, Angle angle, AngleUnit unit) => converter.ConvertToUnit(angle, unit).Value;
            internal static QuantityValue Generic<T, TUnit>(T quantity, TUnit unit) where T : IQuantity<T, TUnit> where TUnit : struct, Enum
                => quantity.ToUnit(unit).Value;
        }

        internal sealed class Quantities(UnitParser parser) : UnitConverter(parser) {
            public new QuantityValue ConvertValue<T, TUnit>(T quantity, TUnit unit) where T : IQuantity<TUnit> where TUnit : struct, Enum
                => QuantityValue.Zero;
        }
        """);
}
