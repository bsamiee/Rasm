using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp;

public sealed class KdTreeCosineTests : CodeFixVerifier<KdTreeCosineRule, CSharpCodeFix, CSharpCodeFixTest<KdTreeCosineRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task TheMetricThatReachesTheTreeDeterminesWhetherPruningIsSound() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;
        using SuperClusterKDTree;

        internal static class Index {
            internal static void Build(IReadOnlyList<double>[] points, int[] nodes) {
                _ = KDTree.Create(points, nodes, {|TRZ3036:DistanceMetrics.CosineDistance|});
                KDTree<double, double, int> tree = new(2, points, nodes, {|TRZ3036:KDTree.CosineDistance<double>|});
                tree.Metric = {|TRZ3036:static (left, right) => KDTree.CosineDistance(right, left)|};
            }

            internal static void Selected(KDTree<double, double, int> tree, bool choose) {
                var metric = tree.Metric;
                if (choose) metric = KDTree.CosineDistance<double>;
                else metric = static (a, b) => KDTree.CosineDistance(a, b);
                tree.Metric = {|TRZ3036:metric|};
                if (choose) metric = KDTree.EuclideanDistance<double>;
                tree.Metric = metric;
            }

            internal static void Assigned(IReadOnlyList<double>[] points, int[] nodes) {
                KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
                var metric = tree.Metric;
                metric = KDTree.CosineDistance<double>;
                tree.Metric = {|TRZ3036:metric|};
                metric = KDTree.EuclideanDistance<double>;
                tree.Metric = metric;
            }
        }
        """);

    [Fact]
    public Task AllowsCoordinateMetricsAndPairwiseCosine() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Collections.Generic;
        using SuperClusterKDTree;

        internal static class Index {
            internal static double Compare(IReadOnlyList<double>[] points, int[] nodes, Func<IReadOnlyList<double>, IReadOnlyList<double>, double> custom) {
                KDTree<double, double, int> tree = new(2, points, nodes, custom);
                tree.Metric = KDTree.EuclideanDistance<double>;
                return KDTree.CosineDistance(points[0], points[1]);
            }
        }
        """);
}
