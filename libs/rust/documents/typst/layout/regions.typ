#let page-regions = {

  // --- [OPERATIONS] --------------------------------------------------------------------

  let boundary(entries, physical, low, high) = {
    if low == high { low } else {
      let middle = low + calc.div-euclid(high - low, 2)
      if entries.at(middle).first() < physical {
        boundary(entries, physical, middle + 1, high)
      } else {
        boundary(entries, physical, low, middle)
      }
    }
  }

  let running(entries, physical) = {
    let first = boundary(entries, physical, 0, entries.len())
    let end = boundary(entries, physical + 1, first, entries.len())
    let on-page = first < end
    (
      previous: if first > 0 { entries.at(first - 1).last() },
      first: if on-page { entries.at(first).last() },
      last: if on-page { entries.at(end - 1).last() },
    )
  }

  let page-regions(
    body,
    marks: (:),
    regions: (:),
    ..settings,
  ) = context {
    if target() == "paged" {
      let scope = here()
      let indexed = marks.pairs().map(((name, selected)) => {
        let entries = query(selector(selected).within(scope))
          .map(mark => (mark.location().page(), mark))
          .sorted(key: entry => entry.first())
        (name, entries)
      })
      let placed = regions.pairs().map(((name, region)) => {
        let content = if type(region) == function {
          context {
            let location = here()
            let physical = location.page()
            region((
              physical: physical,
              logical: counter(page).at(location).first(),
              recto: calc.odd(physical),
              numbering: location.page-numbering(),
              marks: indexed.map(((name, entries)) => (name, running(entries, physical))).to-dict(),
            ))
          }
        } else {
          region
        }
        (name, content)
      }).to-dict()

      set page(..settings.pos(), ..(settings.named() + placed))
      body
    } else {
      body
    }
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  page-regions
}
