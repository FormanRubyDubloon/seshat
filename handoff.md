# Handoff: Seshat initial prototype

> This document was generated with AI.

This is the build brief for the first working prototype of Seshat, a Mac app that brings a user's health data together and charts it. It covers what to build, in what order, every screen required, and how to tell the prototype worked.

Read it with two other sources:

- **intent.md** in this project, for the full product and the reasoning behind decisions.
- **The wireframe canvas**, for the screens: https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ

Where this document and intent.md disagree about the prototype, this document wins. For anything beyond the prototype, intent.md wins.

## 1. What the prototype is for

It tests the three biggest risks in the plan on real data. It is the start of the real app, so the data layer is written properly. The measure screen and the dashboard are built in full. The other screens can be rough.

| Risk | Test |
|---|---|
| Can the app import and store millions of records and stay fast? | Import a full Apple Health export of about 4.6 million records |
| Does the app's own merging match Apple Health? | Compare daily totals for five chosen days |
| Can Swift Charts draw many years of one measure smoothly? | Scroll and zoom an all-time chart of the largest measure |

## 2. Scope

**In, built in this order**

1. Import of Apple's full export into a local database
2. Merging sources by priority for two measures: steps and resting heart rate
3. The measure screen (EXPL-02A), built in full as designed
4. The dashboard (DASH-01A), built in full as designed
5. One Health Auto Export feed joined on top of the import

Steps 1 and 2 are built and tested before any screens.

**Out**

Findings and analysis, experiments, places and time zones, log entry, device and service connections, weather, DNA, the AI provider, iCloud backup, device groups, and the first-run setup wizard.

Items in the sidebar that are out of scope are shown but disabled.

The dashboard and the measure screen are built in full, and both have parts that depend on features in the list above. Those parts are built in place and shown empty or disabled, so the layout is real and the features can be switched on later. Section 5 says which parts.

## 3. Pass criteria

The prototype has worked if all of these hold on an M1 Pro:

- The import of a 2GB export finishes in a few minutes.
- Importing the same export twice creates no duplicate records.
- Daily step totals from the app's merge match the Health app, to within 1%, on five chosen days.
- An all-time chart of heart rate (about 1.3 million records) scrolls and zooms smoothly.
- An all-time chart with a second measure overlaid stays smooth.
- Dashboard boards, tiles and layout are still there after the app is quit and reopened.
- A feed file that overlaps the import by a day adds only the records that are new.
- The chart-styling test (section 6) has been run and its result written down.

## 4. Technology

| Area | Choice | Status |
|---|---|---|
| Language and interface | Swift and SwiftUI | Decided |
| Charts | Swift Charts, behind one internal interface so it can be replaced | Decided |
| Storage | SQLite, through a library such as GRDB | Proposed. Confirm in step 1 |
| Reading the export | A streaming XML reader. The file is never loaded whole | Decided |
| Statistics | Not needed in the prototype | |
| Operating system | Builds and runs on macOS 26. The app proper targets macOS 27 | Decided |
| Language models | None | Decided |

## 5. Screens

Nine screens are required. Each has an ID, used in frame titles on the canvas.

| ID | Screen | Feature | Wireframe | High fidelity |
|---|---|---|---|---|
| CONN-03 | Apple Health import: nothing yet | 1 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-ImportEmpty) | No |
| CONN-04 | Apple Health import: in progress | 1 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-ImportRun) | No |
| CONN-05 | Apple Health import: finished | 1 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-ImportDone) | No |
| SETT-03 | Sources and priorities | 2 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-Priorities) | No |
| SETT-04 | Check against Apple Health | 2 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-MergeCheck) | No |
| EXPL-01A | Explorer: list of measures | 3 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-ExplorerList) | No |
| EXPL-02A | Explorer: one measure | 3 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-MeasureDetail) | [Light](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-MeasureHi), [dark](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-MeasureHiDark) |
| DASH-01A | Dashboard | 4 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-DashGrid) | [Light](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-DashHi), [dark](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-DashHiDark) |
| CONN-06 | Ongoing feed | 5 | [Open](https://claude.ai/artifact/G5hhZrxMPU4xjSu5vjEekQ#artboard-Feed) | No |

Screens without a high-fidelity design are built from standard Mac controls, following the two that have one.

EXPL-02A and DASH-01A are built in full. Where their wireframe and high-fidelity design differ, the high-fidelity design is the one to follow.

All numbers on the canvas are sample values.

### How the screens connect

- The app opens on **CONN-03** until an import has run. After that it opens on **DASH-01A**.
- CONN-03 leads to CONN-04 when a file is chosen, and CONN-04 leads to CONN-05 when the import finishes.
- CONN-05 leads to DASH-01A and to SETT-03.
- A dashboard tile opens **EXPL-02A** for that measure. So does a tile on **EXPL-01A**.
- SETT-03 and SETT-04 link to each other. The "Priorities" link on EXPL-02A opens SETT-03.
- CONN-06 is reached from the Connections list.

### The shell, shared by every screen

- **Sidebar.** Dashboard and Explorer at the top, Connections and Settings at the bottom. Home, Experiments and Log Entry are shown disabled.
- **Sidebar button.** In the toolbar, at the leading edge. It hides the sidebar completely and shows it again. Use the standard SwiftUI split view behaviour.
- **Connections** has a list on the left (Apple Health import, Ongoing feed, then disabled later items) and the chosen item on the right.
- **Settings** has the same layout (Sources and priorities, Check against Apple Health, then disabled later items).

### CONN-03 · Apple Health import: nothing yet

- **Purpose:** get the first import started.
- **Holds:** three short steps for exporting from the Health app on the phone, a drop area, and a "Choose File" button.
- **Accepts:** the export as a zip, or as an unpacked folder.
- **States:** empty; dragging a file over; a file that is not a Health export; a damaged zip; not enough disk space. Each error shows a plain message and leaves the drop area ready.

### CONN-04 · Apple Health import: in progress

- **Purpose:** show that a long import is moving.
- **Holds:** a progress bar; four figures (records read, measures found, sources found, time left); a list of stages, each marked done, working or waiting; a "Cancel Import" button.
- **Stages:** unpacking; reading and storing records; reading workouts and routes; merging sources; preparing chart summaries.
- **Behaviour:** the rest of the app stays empty until the import ends. Closing the window does not stop it. Cancel asks first, then removes everything from this import. If the app quits part way, the next launch offers to carry on or start again.

### CONN-05 · Apple Health import: finished

- **Purpose:** confirm what came in.
- **Holds:** when the import ran and how long it took; four figures (records, measures, workouts, years covered); a table of sources found, with kind, record count and dates; a list of anything skipped.
- **Actions:** "Open the Dashboard", "Review Sources and Priorities", "Import a Newer Export".

### SETT-03 · Sources and priorities

- **Purpose:** show and change the order in which sources are used for a measure.
- **Holds:** a switch between Steps and Resting Heart Rate; a table of sources with order, record count, dates and a "used" tick; a small picture of one afternoon showing each source's coverage and the merged result; a "Use Apple Health's Order" button.
- **Behaviour:** dragging a row changes the order. Unticking "used" leaves a source out. Either change re-merges that measure in the background, and charts update when it finishes.

### SETT-04 · Check against Apple Health

- **Purpose:** test the merge. This is a prototype tool, and worth keeping afterwards.
- **Holds:** a switch between the two measures; three figures (days checked, matching, off); a table of days with the app's figure, Apple Health's figure, the difference and a result.
- **Behaviour:** the user adds a day and types in what the Health app shows. A day within 1% is a match. A day that is off can be opened to show every source's records for that day and which ones the merge used.

### EXPL-01A · Explorer: list of measures

- **Purpose:** reach any measure found in the import.
- **Holds:** a search field; the range control and source button; a list of groups with counts; a grid of tiles, one per measure, each with its name, latest value, a small chart, and a line giving record count, number of sources and merge status.
- **Behaviour:** every measure found is listed, most records first. Each tile opens EXPL-02A.
- **Merge status:** only steps and resting heart rate are properly merged in the prototype. Every other measure shows its first source only, and its tile says so.

### EXPL-02A · Explorer: one measure

Built in full, as in the high-fidelity design.

- **Purpose:** the main chart screen, and the chart performance test.
- **Header:** the path back to the Explorer (for example "Explorer › Heart"), the measure name, a one-line description, and three buttons: "Overlay", "Add to Dashboard" and "Start Experiment".
- **Controls:** grouping (day, week, month); range (7 days, 30 days, 90 days, 1 year, all); a "Sources" button.
- **Stat tiles:** latest, average, range, trend. Each has a line of context beneath, such as the change against the previous period.
- **Chart:** the measure as a line, a shaded band for the usual range, a pointer that reads out the value, date and source under it, a legend, and a strip beneath for moving through all history.
- **Zoom:** pinch or scroll to zoom, drag to pan. Finer data loads as the user zooms in.
- **Overlay:** the button opens a picker of measures. The chosen measure is drawn on the same chart as a dashed line in the second chart colour, on its own scale with its values on the leading side. One overlay at a time. Pressing the button again removes it.
- **Add to Dashboard:** asks which board, then adds a tile for this measure at the end of that board.
- **Source filter:** the "Sources" button opens a popover with "All sources, merged" or "Chosen sources only", a tick list of sources, and a link to change the priority order. Choosing sources draws one line for each.
- **Sources table:** each source, what it provides, its dates, its order, and whether it is shown. The "Priorities" link opens SETT-03.
- **The "per-device detail ends here" marker** is shown once a feed has been joined. Records after it cannot be filtered by source.

**Built in place, but empty or disabled in the prototype**

| Part | In the prototype |
|---|---|
| "Start Experiment" button | Shown, disabled |
| "Finding" marker beside the name | Hidden. There are no findings |
| Events lane above the chart | The lane is drawn and takes a list of events, each with a label and dates. It shows workouts from the import. Away, experiment and logged events come later |
| "Findings and Experiments" tile | Shown with the line "Nothing yet" |
| "Related Trait" tile | Shown with the line "No DNA file added" |
| "Device Groups" link | Shown, disabled. Each device is listed separately |

### DASH-01A · Dashboard

Built in full, as in the high-fidelity design.

- **Purpose:** several measures at a glance, read from summaries.
- **Header:** the title, "Add Chart" and "Edit Layout".
- **Board tabs:** a row of tabs beneath the header, one per board. A board is a named set of tiles with its own layout. The user can add, rename, reorder and remove boards. The last board cannot be removed.
- **Starting boards:** Overview, Sleep, Heart and Training, each filled only with measures found in the import. The designs show the intended tiles. A tile whose measure has no data is left off.
- **Controls:** the range (7 days, 30 days, 90 days, 1 year, all) and the "Sources" button. Both apply to every tile on the board.
- **Grid:** four columns. A tile is 1 or 2 columns wide and 1 or 2 rows tall.
- **A tile holds:** the measure name, a headline number with its unit, the change against the previous period, a small chart, and a source label.
- **Chart types:** bars for daily totals such as steps and sleep, lines for readings such as heart rate, two lines for paired readings such as blood pressure.
- **Opening a tile:** a tile opens EXPL-02A for its measure.
- **Add Chart:** opens a picker of measures, with search, and adds a tile at the end of the board. An "Add Chart" tile at the end of the grid does the same.
- **Edit Layout:** switches the board to editing. Each tile then shows "Move", "Resize", "Pin Range" and "Remove". Tiles are dragged to reorder, and the others make room. Resize steps through the allowed sizes. The button reads "Done" while editing. Changes are saved as they are made.
- **Pinned range:** "Pin Range" fixes one tile to its own range, whatever the board is set to. A pinned tile shows its range as a small label, such as "1 Year".
- **Source label:** steps and resting heart rate show the merged sources. Every other measure shows the one source it is drawn from.

**Built in place, but empty or disabled in the prototype**

| Part | In the prototype |
|---|---|
| "Finding" marker on a tile | Hidden. There are no findings |
| Tiles for logged measures (mood, caffeine) | Left off. There is no log entry |
| Tiles for the band's recovery and strain | Left off unless the import holds them |

"Board Settings" appears on the wireframe but not on the high-fidelity design. Renaming and removing a board are done from a right-click on its tab.

### CONN-06 · Ongoing feed

- **Purpose:** bring in newer data, and test the join with the import.
- **Holds:** the folder being watched, with a "Choose" button; status tiles for the feed and for the join point; a table of recent imports with records added, records already held, and a result; "Import Now" and "Pause" buttons.
- **Behaviour:** the app watches the folder and imports each new file by itself. A file that fails is kept and can be tried again.
- **Prototype scope:** the Records feed only (JSON, aggregation off). The Totals feed is shown as "Not set up".

## 6. Visual design

Three decisions apply to the prototype.

1. **Standard Mac controls and system colours.** Use SwiftUI's built-in split view, toolbar, buttons, segmented controls and tables. This gives the current macOS look and working light and dark mode. No visual identity is applied.
2. **Every visual value in one place.** One theme file holds colours, type sizes, spacing, corner sizes and the chart palette. Every screen reads from it. Values are named by their job, and light and dark mode are two sets of the same names.
3. **One chart-styling test, run early.** Take the all-time chart of the largest measure and push it towards a richer look: line weight, fills, glow, and how it animates when the range changes. Write down what Swift Charts could and could not do. If it falls short, the chart layer is replaced later.

### Theme names and starting values

Taken from the high-fidelity designs. Use the system's own semantic colours wherever one exists, and fall back to these.

| Name | Job | Light | Dark |
|---|---|---|---|
| background | Window content area | #F5F5F7 | #1C1C1E |
| card | Tiles, popovers, toolbar buttons | #FFFFFF | #2C2C2E |
| sidebar | Sidebar panel | #EBEBEF | #262628 |
| text | Main text | #1D1D1F | #F5F5F7 |
| textSecondary | Labels, units, captions | #6E6E73 | #A1A1A6 |
| line | Borders and chart grid lines | black at 10% | white at 13% |
| fill | Selected rows, control tracks, capsules | black at 7% | white at 10% |
| accent | Links and icons | #0068D9 | #4DA3FF |
| chartFirst | First chart series | #007AFF | #0A84FF |
| chartSecond | Second chart series | #1E9E45 | #30D158 |

| Name | Value |
|---|---|
| Body text | 13pt |
| Captions | 12pt, and 11pt for chart axis labels |
| Screen title | 20pt bold |
| Headline number on a tile | 26pt bold |
| Tile corner | 14pt |
| Tile padding | 14pt |
| Gap between tiles | 14pt |
| Tile row height on the dashboard | 178pt |
| Dashboard grid | 4 columns. A tile is 1 or 2 columns wide and 1 or 2 rows tall |

### Charts

- Use Swift Charts defaults unless stated: default series colours, default grid lines, value labels on the trailing side.
- Main line weight 2pt, with rounded joins.
- The usual-range band is the first series colour at about 13% opacity.
- A second series, when shown, is dashed as well as a different colour.
- Small charts on tiles have no axis labels and three faint horizontal lines.
- Respect the system "reduce motion" setting.

## 7. Data rules

### Import (step 1)

- Read `export.xml`, the workout route files and the ECG files. Ignore `export_cda.xml`.
- Keep every record's measure type, value, unit, source name, source version, device (where given), start, end, creation date and metadata.
- Store times in UTC.
- A record is the same as one already held when measure, source, start, end and value all match. It is then stored once.
- The import can be cancelled, resumed after a quit, and run again with the same or a newer export.

### Merge (step 2)

The aim is to match what Apple Health shows. The method below is a proposal, and SETT-04 is the test.

- **Steps, a running total.** Each source's records cover a stretch of time. Work through sources in priority order. A stretch already covered by a higher source is not counted again from a lower one. Where a lower source's record only partly overlaps, count the part that does not overlap, in proportion to its length.
- **Resting heart rate, a single daily reading.** For each day, use the reading from the highest source that has one.
- The starting order is the order Apple Health would use, as far as the export shows it. Where it does not, put watches first, then other wearables, then phones.
- Changing the order in SETT-03 re-merges that measure only.

### Summaries for charts (steps 3 and 4)

- A chart never receives more points than it can show.
- After each import or merge, prepare summaries per measure at hour, day, week and month sizes. Each holds the minimum, maximum, average, sum and count.
- A chart picks the summary size that gives roughly one to two points per pixel of width, and loads a finer size as the user zooms in. Raw records are read only at the closest zoom.
- Lines for readings keep the highs and lows, so spikes are not smoothed away.

### Dashboard tiles and overlay (steps 3 and 4)

- A tile's headline number is the average over the range for readings and for daily totals (steps per day, sleep per night). The unit line says which.
- The change line compares the range with the period of the same length just before it. For "All" there is no change line.
- A tile reads only from summaries, never from raw records.
- Boards, tiles, their order, sizes and pinned ranges are stored in the database.
- An overlaid measure uses the same summary size as the main measure, so the two lines have matching points.

### Feed (step 5)

- Health Auto Export, JSON format, aggregation off. Each record carries a date, a value and a source.
- Running totals in this feed are unreliable and are ignored: steps, active and resting energy, distance, flights, stand time, exercise time and time in daylight. They arrive one row per second with blended source labels.
- Source names are spelled the same as in Apple's export, so the duplicate rule above applies unchanged.
- Each file overlaps the one before by at least a day. The newer copy of a day replaces the older.
- Records the feed adds are marked as coming from the feed, so a later full import can replace them.

### Proposed tables

| Table | Holds |
|---|---|
| sources | One row per source app or device name |
| measures | One row per measure type, with unit, group, and whether it is a running total or a reading |
| records | Every imported record, with its source, times, value, metadata and where it came from (import or feed) |
| workouts | Workouts, with type, source, times and totals |
| priorities | Per measure, the order of sources and whether each is used |
| merged | Per merged measure, the result of the merge, in time order |
| summaries | Per measure and size, the prepared chart points |
| boards | One row per dashboard board, with its name and position |
| tiles | One row per tile, with its board, measure, position, size and pinned range |
| imports | A log of each import and feed file, with counts and result |
| checks | Days entered in SETT-04, with Apple Health's figure |

## 8. Build order and checkpoints

| Step | Build | Done when |
|---|---|---|
| 1 | Import, with CONN-03, 04 and 05 | A full export imports in a few minutes, and a second run adds nothing |
| 2 | Merge for two measures, with SETT-03 and SETT-04 | Five days of steps match Apple Health within 1% |
| 3 | Summaries, EXPL-01A, and EXPL-02A with the chart, zoom and source filter | The all-time heart rate chart scrolls and zooms smoothly |
| 3a | The chart-styling test | The result is written down |
| 3b | The rest of EXPL-02A: overlay, the events lane, and the empty tiles | An overlaid all-time chart stays smooth |
| 4 | DASH-01A with fixed tiles on one board | The dashboard opens in under a second after launch |
| 4a | The rest of DASH-01A: board tabs, Add Chart, Edit Layout, pinned ranges, and "Add to Dashboard" on EXPL-02A | Boards and layout are still there after a relaunch |
| 5 | The feed, with CONN-06 | An overlapping file adds only new records |

## 9. Open points for the builder to settle

- How tile dragging is built. SwiftUI has no ready-made grid that reorders and resizes tiles, so this needs its own layout code. It is the largest piece of screen work in the prototype.
- Whether SQLite through GRDB is the right store. Decide in step 1 from import and query speed.
- How closely the proposed steps merge matches Apple Health. If SETT-04 shows a steady gap, change the method, not the test.
- What Health Auto Export does when one feed file is very large. A week with aggregation off came to 250MB before running totals were excluded.
- Whether a Mac app can watch an iCloud Drive folder reliably, or whether the user should point the feed at a local folder.
