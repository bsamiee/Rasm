// --- [OPERATIONS] ----------------------------------------------------------------------

#let layers(sizes, edges, direction: ltr, rank-gap: 32pt, node-gap: 16pt, component-gap: 24pt, edge-gap: 4pt) = {
  let spacing = (rank: rank-gap, node: node-gap, component: component-gap, edge: edge-gap)
  sys.shoal(sizes, edges, direction: direction, spacing: spacing).nodes
}
