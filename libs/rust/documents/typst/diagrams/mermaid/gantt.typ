#let gantt = {
  import "syntax.typ": items, label, source

  // --- [VALUES] ------------------------------------------------------------------------

  let duration-units = (
    (duration(days: 1), 1, "day"),
    (duration(hours: 1), 24, "hour"),
    (duration(minutes: 1), 60, "minute"),
    (duration(seconds: 1), 60, "second"),
  )

  let calendar-unit = (day: "d", week: "w", month: "M", year: "y")
  let task-states = (planned: none, active: "active", done: "done")

  let directive = regex(
    "(?i-u)^(?:(?:topaxis|inclusiveenddates)\\b"
    + "|(?:section|title|dateformat|axisformat|tickinterval|todaymarker|weekday|weekend|includes|excludes|click)(?u:[\\s\\u{feff}])"
    + "|acctitle$|accdescr(?:$|(?u:[\\s\\u{feff}])*\\{))",
  )

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [DATES_AND_DURATIONS]

  let day(value) = value.display("[year]-[month]-[day]")
  let calendar(values) = values.map(value => if type(value) == datetime { day(value) } else { value }).join(", ")
  let milliseconds(value) = int(calc.round(value.seconds() * 1000))

  let date(value, timed) = day(value) + if timed {
    " " + if value.hour() == none { "00:00:00" } else { value.display("[hour]:[minute]:[second]") }
  } else { "" }

  let interval(value) = if type(value) == duration {
    let elapsed = milliseconds(value)
    let aligned = duration-units.find(((unit, cycle, _)) => {
      let step = milliseconds(unit)
      elapsed > 0 and calc.rem(elapsed, step) == 0 and calc.rem(step * cycle, elapsed) == 0
    })
    if aligned == none {
      str(elapsed) + "millisecond"
    } else {
      let (unit, _, name) = aligned
      str(calc.quo(elapsed, milliseconds(unit))) + name
    }
  } else {
    str(value.count) + value.unit
  }

  // --- [TASKS]

  let dependencies(value, relation) = if type(value) == dictionary { items(value.at(relation, default: none)) }
    else if type(value) not in (datetime, duration) { items(value) } else { () }

  let caption(value) = {
    let text = label(value).trim()
    if text.match(directive) != none {
      "#" + str(text.first().to-unicode()) + ";" + text.slice(1)
    } else {
      text
    }
  }

  let schedule(arranged, ids) = {
    let prerequisites = arranged.map(row => (
      row.id, (dependencies(row.start, "after") + dependencies(row.end, "until")).map(key => ids.at(key)),
    )).to-dict()
    let (scheduled, waiting) = arranged.fold(((:), arranged), ((scheduled, waiting), _) => {
      let ready = waiting.filter(row => prerequisites.at(row.id).all(id => id in scheduled))
      let scheduled = scheduled + ready.map(row => (row.id, row)).to-dict()
      (scheduled, waiting.filter(row => row.id not in scheduled))
    })
    scheduled.values() + waiting
  }

  let task-line(ids, timed, row) = {
    let references(relation, value) = relation + " " + dependencies(value, relation).dedup().map(key => ids.at(key)).join(" ")
    let start = if type(row.start) == datetime { date(row.start, timed) } else { references("after", row.start) }
    let end = row.end
    let finish = if type(end) == datetime {
      date(end, timed)
    } else if type(end) == duration {
      str(milliseconds(end)) + "ms"
    } else if type(end) == dictionary {
      if "until" in end { references("until", end) } else { str(end.count) + calendar-unit.at(end.unit) }
    } else if end == none and (row.milestone or row.vertical) {
      "0s"
    } else {
      references("until", end)
    }
    let fields = (
      task-states.at(row.state),
      if row.critical { "crit" },
      if row.milestone { "milestone" },
      if row.vertical { "vert" },
      row.id, start, finish,
    ).filter(it => it != none)
    caption(row.label) + ":" + fields.join(", ")
  }

  // --- [EMISSION]

  let gantt(
    tasks,
    axis-format: none,
    ticks: none,
    top-axis: false,
    today: false,
    excludes: (),
    includes: (),
    week-start: none,
    weekend: none,
    inclusive-end: false,
    order: "section",
    ..options,
  ) = {
    let rows = tasks.pairs().enumerate().map(((index, (key, task))) => (
      (label: key, section: none, end: none, state: "planned", milestone: false, critical: false, vertical: false)
      + task + (id: "t" + str(index))
    ))
    let ids = tasks.keys().zip(rows.map(row => row.id)).to-dict()
    let timed = rows.any(row => (row.start, row.end).any(value => type(value) == datetime and value.hour() != none))
    let sections = ((none,) + rows.map(row => row.section)).dedup()
    let arranged = sections.map(section => rows.filter(row => row.section == section)).flatten()
    let ordered = if order == "dependency" { schedule(arranged, ids) } else { arranged }

    source(
      "gantt",
      (
        "dateFormat YYYY-MM-DD" + if timed { " HH:mm:ss" } else { "" },
        if axis-format != none { "axisFormat " + axis-format },
        if ticks != none { "tickInterval " + interval(ticks) },
        if top-axis { "topAxis" },
        if inclusive-end { "inclusiveEndDates" },
        if today != true { "todayMarker " + if today == false { "off" } else { today } },
        if excludes.len() > 0 { "excludes " + calendar(excludes) },
        if includes.len() > 0 { "includes " + calendar(includes) },
        if week-start != none { "weekday " + week-start },
        if weekend != none { "weekend " + weekend },
        ((none,) + ordered).windows(2).map(((previous, row)) => (
          if row.section != (if previous == none { none } else { previous.section }) {
            "section " + if row.section == none { "#8288;" } else { label(row.section) }
          },
          task-line(ids, timed, row),
        )),
      ),
      ..options,
    )
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  gantt
}
