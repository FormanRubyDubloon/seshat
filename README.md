# Seshat

A Mac app that brings Apple Health data together and charts it. See `handoff.md` for the prototype brief and `intent.md` for the product.

## Layout

| Folder | What |
|---|---|
| `SeshatKit/` | Swift package: `SeshatCore` (database, import, queries), the `seshat-import` command-line tool, and tests |
| `App/` | The Mac app (`Seshat.xcodeproj`), SwiftUI, using `SeshatCore` |
| `data/` | Your Apple Health export. Ignored by git |

## Run

Open `App/Seshat.xcodeproj` in Xcode and run. Use the Release scheme setting (Product › Scheme › Edit Scheme › Run › Build Configuration) when timing imports; a Debug build imports about four times slower.

The database lives at `~/Library/Application Support/Seshat/seshat.sqlite`. Delete it to start from nothing.

Command-line import, for timing without the app:

```bash
cd SeshatKit && swift run -c release seshat-import ../data/export.zip --db /tmp/seshat-test.sqlite --fresh
```

Options: `--resume` carries on an interrupted import, `--cancel-after <seconds>` tests cancelling.

Tests: `cd SeshatKit && swift test`.

Chart benchmark: `App/build/Build/Products/Release/Seshat.app/Contents/MacOS/Seshat --bench-chart <output file>` opens heart rate and times zooming and panning, alone and with an overlay. `--shots <folder>` saves pictures of the measure screen, `--dash-shots <folder>` of the dashboard, and `--feed-shots <folder>` of the Ongoing feed screen, and `--bench-dashboard <file>` times the dashboard from launch until every tile has its figures.

## Step 1 results (M1 Pro, the 190 MB zip / 2.0 GB export.xml)

- Full import: 15 to 18 seconds for a 2 GB export of about 4.6 million records, with workouts, routes and ECGs.
- Same export again: 0 records added; every record is recognised as already held.
- Records that repeat another exactly (same measure, source, start, end and value) are stored once; an independent count over export.xml agrees.
- An import stopped partway (process killed) carries on from its last committed batch and ends with exactly the same records as a clean run.
- Cancelling removes everything that import added, in about 4 seconds, and keeps earlier imports.

## Decisions

- **SQLite through GRDB: confirmed.** GRDB handles the schema, migrations and reads. The one hot path, inserting records, binds values straight through SQLite's C API on a statement GRDB prepared. Inserts are not the bottleneck: parsing and inserting overlap, and the whole import is close to the time it takes just to decompress and scan the file (about 8 s).
- **Nothing is unpacked to disk.** export.xml is decompressed in 1 MB chunks straight into a libxml2 push parser, so a 2 GB file needs no extra disk space and little memory (peak about 300 MB).
- **Three threads:** export.xml on one, routes and ECGs on a second, the database writer on a third.
- **Duplicate rule** is a unique index on (measure, start, source, end, value). The same index serves time-range reads of one measure, so there is no second index to maintain.
- **Repeated text is stored once:** sources, devices (with the per-record memory address removed), app versions and units each have their own table.
- **Kept whole as JSON:** each record's metadata (including heartbeat series), and every workout, blood pressure reading and activity summary, so nothing in the export is thrown away.
- **Not stored:** `export_cda.xml` (a clinical copy of the same data), the Health profile's personal details, and the name and date of birth in ECG files.

## Step 2: merging sources (steps and resting heart rate)

- `SeshatCore/Merge/Merger.swift` merges by source priority. Steps: the clock is cut into quarter hours; each quarter hour takes the highest source with any record touching it, and counts only that source's records there, each in proportion to how much of it falls inside. This matched the Health app on all five checked days (within one step); an exact-overlap version was 12–24% off. Resting heart rate: each day takes the reading from the highest source that has one.
- Starting order: watches, then phones, then other wearables (a list of common makers), then other apps; latest-used first within a group. The export doesn't record Apple Health's own order. The brief's fallback put wearables above phones, but the Health app's figures only match with WHOOP below the phone, as Apple ranks its own devices above apps.
- Days are the Mac's current time zone, as the Health app uses the phone's.
- Merge takes about 0.5 s for steps and 0.01 s for resting heart rate on the real export. It runs at the end of every import, after a discard, and in the background after any change on Settings → Sources and priorities.
- Settings → Check against Apple Health holds the days typed in from the Health app. Within 1% (or 1 bpm) is a match. Clicking a day shows every source's records and what the merge used.
- `seshat-import merge` re-merges from the command line and prints the order and suggested days to check.
- Five days checked against the Health app's step totals all match.

## Step 3: the measure screen

- `SeshatCore/Summaries/` keeps hour, day, week and month summaries (min, max, sum, count) for every measure, for the main line (`source_id` 0) and for each source alone. Building them takes about 3.7 s for the whole export; any chart read takes under 1 ms. They are rebuilt after every import and after a priority change.
- The main line is the merge for steps and resting heart rate. Other measures aren't merged yet, so each hour shows the highest source in the order that has data then (not the first source only, so all-time history isn't cut short).
- A day's reading average is the mean of its hourly averages, so a burst of readings during a workout doesn't outweigh the rest of the day.
- The chart picks the summary size for about one point per pixel; it shows raw records once less than a day is in view. Lines break at gaps in the data.
- Explorer lists every measure; clicking one opens its screen (EXPL-02A). Add to Dashboard (step 4a) and Start Experiment are shown but disabled.
- Smoothness on the all-time heart rate chart: 52–60 fps zooming and panning, alone and with the overlay. Details and the chart-styling test: `docs/chart-styling-test.md`.

## Step 4: the dashboard

- Boards and tiles live in the `boards` and `tiles` tables (`SeshatCore/Dashboard/Boards.swift`). Every change is written as it's made: board order and names, each board's range and source choice, tile order, size and pinned range. A test reopens the database and checks it all comes back.
- The starting boards (Overview, Sleep, Heart, Training) are made once, after the first import, with the designs' tiles for measures the import holds. Mood, caffeine, bedtime, and a band's recovery and strain are left off.
- Tiles read summaries only. The headline is the average a day (or night) for totals and the average reading otherwise; the change line compares it with the stretch of the same length just before. Blood pressure shows systolic and diastolic as two lines.
- The workouts tile reads the workouts table (a few thousand rows). Workouts that overlap in time, from different sources, count once.
- The grid is a custom SwiftUI `Layout`: four columns, tiles placed in order at the first free spot, as a CSS grid does. Dragging a tile while editing moves it, and the others make room.
- Boards are renamed, moved and removed from a right-click on their tab. The last board can't be removed.
- The dashboard is ready about 0.5 s after launch, with all six Overview tiles filled.

## Step 5: the Health Auto Export feed

- `SeshatCore/Feed/FeedImporter.swift` reads Health Auto Export's JSON (Summarize Data off). Each record is matched against what the database holds by measure, source, start time and value (allowing for rounding). A match counts as "already had"; anything else is added, marked with a feed import.
- For the days a file is named after (`HealthAutoExport-2026-12-10.json`), the newer copy replaces the older: feed records from earlier files that this one no longer has are removed. Records from the full import are never removed by the feed. A later full import takes over the feed's records up to its export date.
- Left out, as the brief says: running totals (steps, energy, distance, flights, stand and exercise time, daylight), stand hours, readings credited to two sources at once, and workouts. Each file's notes list what was skipped.
- Units are converted to the ones the import keeps; percentages arrive out of 100 and are stored as fractions, as Apple's export does.
- The app watches the chosen folder (file events, and a look every minute for iCloud Drive) and imports each new or changed file. A file that fails stays in the folder, and Import Now tries it again.
- Checked on two real feed files against a copy of the database: a fully overlapping day added nothing, a later day added only what came after the export, and the same file again added nothing. A file with new heart rate takes a few seconds, mostly rebuilding heart rate's summaries, off the main thread.
- `SESHAT_DATABASE=<file>` runs the app on another database, and the `realFeedFiles` test (with `SESHAT_REAL_FEED` and `SESHAT_FEED_FILES`) replays feed files against one.

## Second brief, step 1: devices and their kind

- **Tables.** What was a source (one `sourceName`) is now a **device**; what was a device (one `HKDevice` description) is now **hardware**. Records, workouts and correlations point at a device (`device_id`) and keep their hardware (`hardware_id`). A new `sources` table holds what gets a place in the priority order. Migration `v6-devices` renames in place and keeps every id, so nothing is renumbered; it takes about 8 s on the full export.
- **For now each device is its own source, with the same id**, so the per-measure priority orders, merged rows, summaries and boards (all keyed by `source_id`) mean what they did. Combining devices by type is step 2.
- **How a device's kind is found** (`SeshatCore/Sources/Devices.swift`). A record written by a watch or phone itself names Apple hardware (`Watch6,2`, `iPhone14,2`) and its `sourceVersion` is that hardware's system version. An app running on a watch or phone (Clock, Blood Oxygen, Strong, Workouts, pliability) names the same hardware but carries its own app version, so it is an app. Names with no Apple hardware are apps. A name whose records point both ways, or that has only feed records (the feed carries no hardware), is Not sorted.
- **Records without hardware details** belong to their device by name like any other; the kind is decided once per device from the records that have details.
- `seshat-import devices [--db path]` lists every device with its kind, counts, dates and the reason. `seshat-import merge` now also prints the saved checks.

## Second brief, step 2: combined sources and one order

- **Sources** (`SeshatCore/Sources/SourceOrder.swift`). Watches are one source, "Apple Watch"; phones another, "iPhone"; each app, and each device that isn't sorted, is a source of its own. Inside a combined source the device with the most recent record comes first. A device first seen in a later import joins its type's source at the top and is marked `is_new`, for the Sources tab to mention.
- **One order**, held on `sources.position` and `devices.position`, with "used" on both. The prototype's `priorities` table is gone. Migration `v7-combined-sources` takes the prototype's steps order as the starting order (its devices' sources first, in that order) and adds the rest by group: watches, phones, apps from other wearables, other apps, then anything not sorted; most recent first. (The brief put wearables' apps above phones; on the developer's export that order no longer matched the Health app on steps, so phones come first.) Boards that showed one device now show its source. The migration re-merges and rebuilds the summaries: about 12 s in all on the full database, once.
- **Merging takes a flat list of devices** (`SourceOrder.flatOrder`: each used source in order, its used devices in their inner order), so a later step can pass a different list. Steps and resting heart rate merge as before, a device at a time; `merged` keeps both the source and the device.
- **Changing the order** (`SourceOrder.setOrder`) re-merges both merged metrics (0.7 s) and rebuilds every chart summary (3.8 s).
- `seshat-import merge [--summaries]` prints the order with each combined source's devices, re-merges, and prints the checks.

## Second brief, step 3: a merge for every kind of metric

- **Kinds** (`SeshatCore/Merge/MergeKind.swift`, kept in `measures.merge_kind`). Running totals: everything the catalog adds up (steps, energy, distance, flights, exercise and stand time, time in daylight, nutrition). Stretches of time: sleep and mindful sessions. Single daily values: resting and walking heart rate. Everything else, listed or not, is readings.
- **Running totals** merge as steps did, in quarter hours. **Daily values** as resting heart rate did.
- **Stretches** merge in exact time: each moment belongs to the highest device that covers it, and the stage comes from that device. Sleep has three layers merged apart (asleep, awake, time in bed), so neither a phone's time in bed nor a watch's short awake spell hides another device's sleep, which is what matches the Health app. A night counts for the morning it ends: sleep ending from 18:00 belongs to the next day.
- **Readings**: every reading from every used device is kept (`ReadingsRule.keepAll`), because that is what Apple Health does: checked heart rate ranges matched only this way. The brief's proposed rule, keeping only the higher device's readings in a minute two devices share, is still there as `.higherSourcePerMinute`.
- **Every chart's main line now comes from the merge**; nothing is "highest source each hour" any more.
- **Check against Apple Health** also offers active energy (kcal), sleep (minutes asleep) and heart rate (the day's average). Differences are worked out from the rounded figures, so none reads "+0".
- **Timings** on the full database: merging every metric 15 s, then every chart summary 5 s. A full import now takes about 44 s, as it ends by merging every metric. Migration `v8-merge-kinds` re-merges once, about 22 s. The database grows by about 270 MB.

## Second brief, step 4: re-merging in the background

- **`Remerger`** (`SeshatCore/Merge/Remerger.swift`) re-merges every metric on a thread of its own. Each metric's merge and chart summaries are written in one short write, so a chart keeps its old figures until that metric's new ones are in, then changes at once. Metrics on the dashboard's boards go first, then the rest, most records first. A new request while a run is going starts it again from the top once the metric in hand is done.
- **When it runs**: after a change on Sources and priorities (the order or "Used" is saved at once, the merge follows) and after an import. The app's import no longer merges at the end (`HealthImporter.mergesAtEnd = false`). The command-line import still does, unless given `--background-merge`.
- **Progress** shows at the foot of the sidebar and on Sources and priorities: "Merging sources: 12 of 89 metrics".
- **Charts** reload when their own metric is done (`AppModel.measureVersions`), not when the whole run ends.
- **The app stays usable**: dashboard changes (range, source, tiles, boards) are written off the main thread and shown at once from memory. The longest single write in a re-merge is heart rate, about 5 s, and before this a range switch made during it would have frozen the window that long.
- **Starting boards** are now made from the metrics that have records, not from chart summaries, so a fresh import's dashboard is there before the background merge, and its metrics are merged first.
- **Timings** on the full database: whole re-merge about 21 s in the app, with the dashboard's 8 metrics done after 2.7 s. Switching the dashboard's range every second during it, the main thread was never held up longer than 51 ms (`Seshat --bench-remerge <file>`). A full import now takes about 19 s, then about 18 s of background merging. `seshat-import remerge` times each metric; `seshat-import checks` prints the checks without merging.

## Second brief, step 5: the Sources and Priorities tabs

- **Settings** has its sections as tabs across the top, as a scope bar: Sources, Priorities, Workouts, Check against Apple Health, Places, Privacy, iCloud backup. Workouts, Places, Privacy and iCloud backup are shown disabled.
- **Sources (SETT-05)**: each source is a tile with its name, how many devices it holds (or "App"), its kind, records and dates, and a table of its devices: order, name as in the export, records, dates and "Used". Rename… changes the source's name only. Split Up makes one source per device in the old one's place. Combine Devices… makes two or more sources one, in the highest one's place. Devices can be dragged within a source to change the inner order, or onto another source to move there (also "Move to" in a device's menu). New devices are marked "New" until the tab has been shown. Every change re-merges only the metrics the changed devices record (`SourceEditing`, `Remerger.request(measures:)`).
- **Priorities (SETT-03B)**: "One order for all metrics" is chosen; "Priority groups" is shown, disabled, as later. The table lists order, source (with its device count), its devices, dates and "Used"; rows drag to reorder, and a link opens the Sources tab. Changes re-merge every metric in the background, with progress shown.
- **"Measure" is "metric"** everywhere in the interface.
- **The background re-merge runs at user-initiated priority**, and holds off App Nap while it runs. At utility priority, with the window in the background, a 20 s re-merge took over 2 minutes.
- **Checked on a copy of the full database** with `Seshat --sources-shots <folder>`, which pictures both tabs, then makes one change through each tab's own calls and pictures the steps chart before and after: leaving a device out on Sources (about 20 s to re-merge its 31 metrics) and a source out on Priorities (every metric, 10 to 20 s) each changed the chart, and putting them back restored it.

## Second brief, step 6: checking any metric, and the metric screen's sources

- **Check against Apple Health (SETT-04)** has a picker of every merged metric, grouped as in the Explorer, instead of a switch between a few. What is compared, and what counts as a match, follow the metric's kind: a running total compares the day's total and a stretch of time the day's total time (sleep: time asleep for the night ending that morning), both within 1%; a single daily value compares the day's value, within one unit; readings compare the day's average, within 1%. The help in "Add a Day" follows the kind too. Opening a day lists every record labelled with its source and its device.
- **Sources for This Metric and the sources popover (EXPL-02A)** list combined sources with their device count, and their devices under them. In the popover a combined source opens to tick single devices; each choice draws a line of its own. Devices of combined sources get their own summaries (`source_id` is minus the device's id), built with the rest; a full re-merge went from about 20 s to about 25 s. The popover's link is "Priorities" and opens the Priorities tab.
- **The status line (EXPL-01A)** no longer mentions "first source only".
- **The chart's hover card** gives the time on a line of its own (a record's time, or the hour a point covers), so it is never cut short.
- `Seshat --step6-shots <folder>` pictures the check screen and a chart with each watch on its own line and the hover card.
- **Older days and a travel day (pass criteria, section 3):** steps on a day from the oldest phone, on the day that phone was replaced, and just after WHOOP started all match Apple Health. The day checked in another time zone (Bogotá, six hours behind) matches too: the Health app on the phone, now back in the UK, shows that day by the phone's current time zone, as this app does by the Mac's. It would differ if the phone were read in another zone; the brief records it rather than passing or failing it.

## Third brief, step 1: a folder for each feed

Health Auto Export names every automation's files the same way (`HealthAutoExport-2026-50.json`, one a week, rewritten each day), so each of the four feeds (Records, Totals, Workouts, State of Mind) has a folder of its own, chosen on the Ongoing feed screen. The one folder of the first feed becomes the Records folder.

- **New and changed files.** `feed_files` keeps a SHA-256 of each file's contents. A file is read again only when its contents change; a new date on the same contents is noted and left. A file changed in the last 5 seconds, or one iCloud Drive hasn't finished bringing down, waits for the next look (the folder watcher, or the once-a-minute check).
- **The right kind for its folder.** `FeedFileKind` reads a file as a stream and decides by what it holds, never its name: a metrics file with any row off the hour is Records; one with every row on the hour is Totals; one with every row at midnight is a daily summary; a workouts or state of mind section makes it Workouts or State of Mind. A file of the wrong kind, a daily summary ("set Time Grouping to Hours") or a file that isn't Health Auto Export's is not imported, is left where it is, and is listed with the reason.
- **Only Records is imported so far.** Files in the other three folders are checked and kept; their importers come in later steps, and they are read then without needing to change.
- Checked against the real files of the four automations and a copy of the database: each file is recognised as its own kind; an unchanged file and a touched one are passed over; a rewritten week-50 file is picked up and imported again in under a second; a totals file in the Records folder is refused and left in place.

## Third brief, step 2: reading a totals file

`TotalsImporter` reads a Totals feed file (Summarize Data on, grouped by hour) into `feed_totals`, one row per metric and hour.

- Only the eight running totals are read: steps, active and resting energy, walking and running distance, flights, stand time, exercise time and time in daylight. Every other metric in the file is counted in a note and left to the Records feed.
- Each row's time and offset give the hour's start in UTC. The unit is read from the file and converted to the one the app keeps (energy arrives in kJ and is kept in kcal). The blended source on a row is ignored, and no device is made for it.
- An hour already held takes the newest file's figure, the unfinished current hour included. "Already had" counts hours whose figure didn't change; "Records added" counts hours stored or replaced. An hour an earlier copy of the same week held and the rewritten copy no longer has is removed.
- A records file's running totals are still not stored.
- The hours aren't used in charts or totals yet: joining them to the app's own merge is step 3.
- Checked against the real totals files and a copy of the database: the two weeks stored about 500 hours each across the eight metrics; the same file read again changed nothing; week 50 rewritten with one more day added that day's hours and left the rest as they were.

## Third brief, step 3: joining totals to history

For the eight running totals, the main line is the app's own merge up to the join point (the end of the last full import) and the Totals feed's hours after it (`FeedJoin`). Every merge of a running total ends by replacing its pieces from the join on with the feed's hours, marked as "Apple Health totals"; a piece crossing the join keeps only its part before it. The summaries are built from that merge, so a chart reads as one line across the join, and after it the finest detail is an hour. Per-source and per-device lines stop at the join. A day's detail on the check screen lists the feed's hours as "Apple Health totals". Importing a totals file re-merges and rebuilds the summaries of the metrics it holds.

- **The join day goes to the feed whole.** The brief has the feed take over at the hour holding the join point. But an export lacks whatever reaches Apple Health after it is made, and on the real join day that was over a third of the day's steps: the band writes a day's steps as one record, late. So when the feed has the join day's earlier hours, it takes over from that day's local midnight, and the join day matches Apple Health. Without them, it takes over at the join hour as the brief says.
- **Checked on a copy of the database** against the developer's Health app figures, at the real join and with the join moved back six days: the join days match exactly, and other feed days are within one step, except two within 1% and the Monday a week's file starts on, which comes out low as section 2 of the brief warns (flagged in step 7, not repaired).
- **The hours a totals file leaves out are not missing data.** For every one of the eight metrics, each day before the join from the feed matches the app's own merge, and no hour the feed leaves out has anything in the app's own merge, except for steps where the band's day-long records fall into different hours.

## Third brief, step 4: a newer full import moves the join

The join point is the latest export date among full imports, the one being finished included: an import merges before it marks itself finished, so its own merge already joins at its own end. The feed's hours before the new join stay in `feed_totals` and are left out of every total (the day detail still lists them, counted as 0). Those days go back to the app's own merge, and each source and device has its own line on them again. The new join day is the feed's whole, as in step 3, when the feed has that day's earlier hours.

Checked with a test that runs two full imports around a totals file: after the first, the days from the first export's end read the feed's figures and have no per-source lines; after the newer export, the days it covers read the app's own merge and have their per-source lines back, the new join day and later read the feed, and every feed hour is still stored.

## Third brief, step 5: Workouts and State of Mind files

- **Workouts** (`WorkoutsImporter`) go into the workouts table the full import fills, with Health Auto Export's ID (`hae_id`) and where they came from (`origin`, import or feed), so they show in the events lane above every chart. Each keeps its name as Health's activity type ("Outdoor Walk" becomes Walking), its source, start, end, duration, active energy in kcal, distance in km, a route where the source recorded one (into `routes` and `route_points`), and the whole entry, heart rate and metadata included, as JSON.
- A workout is already held when its ID came in an earlier file, or when the full import has one from the same source with the same start and end, to the second (source names are compared without the non-breaking spaces the feed writes). Such a workout takes the ID. Two sources' copies of one session are both kept. A newer full import's copy of a feed workout replaces it.
- **State of Mind** entries (`MindImporter`) are kept by ID in `mind_entries`, with their kind, rating, classification, labels and associations. Each rating is also a reading of a new metric, Mood (from -1 to 1, in Mindfulness), so it can be charted and overlaid. An entry edited on the phone replaces the older copy. Entries carry no source, so their readings are credited to one device named State of Mind.
- Checked against the real files and a copy of the database: every workout the full import already had was matched (20 across the two weeks), the four from after the export were added, one with its route, and reading both files again added nothing. Both mood entries were added once, and Mood is listed among the metrics.

## Third brief, step 6: the feeds screen and the setup guide

- **Ongoing feeds** (CONN-06A) shows the four feeds in one table: what each carries, its folder with Choose…, the time its data runs up to, and a status. The statuses are Up to date, Quiet for N days (no file in the folder has changed for two days or more), Paused, Not set up (no folder chosen, or no file has arrived in it yet; it links to the setup guide) and Folder not found.
- Above the table, one line gives "Up to date as of" the time of whichever needed feed (Records or Totals) is furthest behind. If one is behind, the line says which and what stops there, and it says where the feeds join the full import.
- **Recent imports** is one table for all four feeds, newest first. Each row has when, which feed, which file ("Week 50") and whether it was new or changed, what was added (records, hours, workouts or entries), what was already held or replaced, and the result. A file that couldn't be read has Try Again. A file in the wrong folder is not imported, and its row says what it is and links to the setup guide.
- Header buttons: Setup Guide, Import Now and Pause (Resume while paused).
- **Setup guide** (CONN-07) is plain text: the four automations and their settings, the settings all four share, and the eight metrics to untick in the Records automation.
- The Records feed now records how far its data runs, as the other three already did.
- `Seshat --feed-shots <folder>` draws the feeds screen, the same screen paused, and the setup guide, off screen.

## Third brief, step 7: freshness, the quiet-feed warning and the first-day mark

- The Connections item and the screen are now called **Feeds**.
- **Dashboard (DASH-01A):** a short line beside the range control, such as "Up to date as of today, 08:14". It opens Feeds. The time is the "data up to" time of Records or Totals, whichever is further behind (`Freshness`). If either is quiet (no file changed for two days) or its folder has gone, the line leads with a warning: "The Totals feed has been quiet for 2 days".
- **Priorities (SETT-03B):** one line under the order table: days after the last full import use Apple Health's own totals for steps, energy and distance, so this order does not change them.
- **The first day of a week's totals file (`FirstDayCheck`):** for each of the eight running totals, the first local day of each Totals file that falls after the join is marked "may be incomplete" on the metric screen when it is under three quarters of the median day of the eight weeks before. The figure is not repaired. Days a full import covers are never marked, so a newer full import clears the mark. Checked on a copy of the developer's data with the join moved back: the low first day the brief describes was marked for steps, and also for resting energy and flights climbed.

## Installing the app

Run `App/install.sh` with Seshat closed. It builds Release and installs `/Applications/Seshat.app`, which is the one copy to launch. The copy it replaces is moved to `~/Applications/Seshat old builds/<date time>`. Feed folders, sources and all data are kept in `~/Library/Application Support/Seshat`, so they carry over from build to build.
