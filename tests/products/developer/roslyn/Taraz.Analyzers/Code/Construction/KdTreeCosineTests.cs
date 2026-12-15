using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class KdTreeCosineTests : CSharpAnalyzerVerifier<KdTreeCosineRule> {
    [Fact]
    public Task ReportsCosineAtTheTreeMetricBoundary() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;
        using SuperClusterKDTree;

        internal static class Index {
            internal static void Build(IReadOnlyList<double>[] points, int[] nodes) {
                _ = KDTree.Create(points, nodes, {|#0:DistanceMetrics.CosineDistance|});
                KDTree<double, double, int> tree = new(2, points, nodes, {|#1:KDTree.CosineDistance<double>|});
                tree.Metric = {|#2:static (left, right) => KDTree.CosineDistance(left, right)|};
            }

            internal static void Assigned(IReadOnlyList<double>[] points, int[] nodes) {
                KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
                var metric = tree.Metric;
                metric = KDTree.CosineDistance<double>;
                tree.Metric = {|#3:metric|};
                metric = KDTree.EuclideanDistance<double>;
                tree.Metric = metric;
            }
        }
        """,
        Diagnostic().WithLocation(0), Diagnostic().WithLocation(1), Diagnostic().WithLocation(2), Diagnostic().WithLocation(3));

    [Fact]
    public Task AllowsCoordinateMetricsAndPairwiseCosine() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Collections.Generic;
        using SuperClusterKDTree;

        internal static class Index {
            internal static double Compare(IReadOnlyList<double>[] points, int[] nodes, Func<IReadOnlyList<double>, IReadOnlyList<double>, double> custom) {
                _ = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
                KDTree<double, double, int> tree = new(2, points, nodes, custom);
                tree.Metric = KDTree.EuclideanDistance<double>;
                return KDTree.CosineDistance(points[0], points[1]);
            }
        }
        """);
}
