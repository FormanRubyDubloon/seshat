# Intent: Quantified Self Mac app (working title)

> This document was generated with AI.

## What this is

A Mac app that brings together my health data, shows it in beautiful interactive charts, and finds trends I wouldn't spot myself. Apple Health is the main source. The app adds weather and other context, my own manual entries, and my DNA data as background for the analysis.

A second phase adds my own iPhone app, which replaces the third-party export app and lets me log entries on the phone.

## Who it's for

Me first. Others may use it later, so choices made now should not block a release: no hard-coded personal details, sources and measures are configurable, and the app stays on the wellness side of the line (it describes patterns, it does not diagnose or give medical advice).

## Principles

- **Apple Health is the base.** The app keeps HealthKit's own structure: measure types, units, source app, source device, and metadata. Nothing is thrown away on import.
- **My data stays mine.** Everything is stored and analysed on the Mac. See Privacy.
- **Charts are the product.** Visual quality, interaction and animation matter as much as the analysis.
- **Honest findings.** Every finding shows how much data it rests on and how strong the pattern is. With many measures, some patterns will appear by chance, and the app should say so rather than overclaim.

## How data gets in

Macs cannot read Apple Health directly, so the phone has to send the data.

- **Phase 1:** Health Auto Export on the iPhone sends data on a schedule. The Mac app watches for new exports and imports them without me doing anything.
- **Phase 2:** my own iPhone app replaces Health Auto Export.

Imports must be safe to repeat: the same record arriving twice is stored once.

## Sources and merging

Several sources write to Apple Health: a watch, a phone, a fitness band, a scale and blood pressure cuff, and a handful of apps.

- By default the app **merges** sources into one series per measure, the way Apple Health does, using a priority order per measure so overlapping records are not counted twice.
- Any chart or analysis can be **filtered** to one or more sources or devices.
- The priority order per measure is editable in settings.

## Structure of the app

1. **Home: findings.** A summary of what the app has found recently, each finding backed by a chart.
2. **Dashboard.** A grid of charts I choose and arrange.
3. **Explorer.** Every measure, browsable, with the ability to overlay any measure on any other, change the time range, and filter by source.
4. **Log.** Quick entry for manual data (see below).
5. **Settings.** Sources, priorities, data connections, privacy controls.

## Visual design

- **Style: expressive.** Dark, vivid, glowing charts in the spirit of the best fitness apps.
- **Light and dark mode**, following the system setting. Light mode is designed in its own right, not a washed-out copy of dark.
- **Interactive:** hover for values, drag to select a range, zoom, overlay measures, switch between day, week, month, year and all time.
- **Animated:** charts animate when they load, when the time range changes, and when measures are added or removed. Animation should help me follow what changed, and respect the system "reduce motion" setting.
- Colour is never the only way a chart carries meaning.

## Analysis

All five kinds are wanted. They are listed in the order they become useful, since some need more history than others.

1. **What's changing.** Slow shifts over weeks and months, shown before I'd notice them.
2. **What's unusual.** Days or readings outside my normal range, with likely causes.
3. **Did the experiment work.** I mark the start of a change (a supplement, a new bedtime) and the app compares before and after.
4. **What affects what.** Relationships between measures, including delayed ones (for example, alcohol today and HRV tomorrow).
5. **What's coming.** Forecasts of where a measure is heading at the current rate.

Statistics and on-device machine learning do the finding. An AI model is used only to explain findings in plain English and to let me ask questions about my data in words.

## Manual capture

Data that Apple Health doesn't hold, or that I'd rather log myself:

- Mood, energy, focus and stress ratings
- Caffeine and alcohol, with timing
- Supplements and medications
- Symptoms and illness
- Free-form tags for experiments ("sauna", "late meal", "cold shower")

In phase 1 these are logged on the Mac through a quick-entry window. In phase 2 they can also be logged on the phone.

## Other data sources

| Source | When |
|---|---|
| Weather (temperature, humidity, pressure, UV) | First release of extra sources |
| Air quality and pollen | First release of extra sources |
| Daylight hours, sunrise and sunset | First release of extra sources |
| Screen Time | First release of extra sources, if a reliable way to read it exists |
| Blood test results | Later |
| Journal app (entry frequency, word count, tags) | Later |
| Music listening | Later |
| Continuous glucose | Later |
| Calendar, location history, direct connections to device makers | Not planned |

Extra sources are built as separate connectors so new ones can be added without changing the rest of the app.

## DNA

- I upload my **consumer DNA test's raw data file**.
- The app reads well-studied variants in three areas: **traits linked to what I track** (caffeine metabolism, sleep timing, alcohol response and similar), **nutrition** (vitamin and nutrient processing), and **fitness** (training response, recovery and injury tendencies).
- Results are used as **background for other analysis**. Example: "you're likely a slow caffeine metaboliser, and your data shows afternoon coffee shortens your sleep."
- Each result names the variant, the evidence behind it, and how confident that evidence is.
- **No disease risk or medication response** in this version. The analysis is built so more areas can be added later.

## Privacy and storage

- All data is stored on the Mac. All statistics and machine learning run on the Mac.
- The only data that leaves the machine: requests for public data (weather, air quality), and **summaries** of findings sent to an AI model for explanation, only when I choose.
- Raw records are never sent to the AI model.
- **DNA data never leaves the Mac under any setting.**
- One Mac for now. Syncing between Macs is undecided.

## Build

- Native Swift and SwiftUI.
- Swift Charts where it's good enough, and a **custom chart engine** where it isn't, to reach the expressive style and animation quality.
- Apple's own tools for on-device machine learning.
- Code for the data model and import is written so the phase 2 iPhone app can share it.

## Release steps

**Version 1 (narrow)**
- Import from Health Auto Export
- Merge sources, with filtering
- Explorer with high-quality interactive, animated charts
- Light and dark mode

**After version 1, added in steps**
1. Home screen with "what's changing" and "what's unusual"
2. Weather, air quality, daylight, Screen Time
3. Dashboard
4. Manual capture on the Mac
5. Experiments, relationships and forecasts
6. AI explanations and questions
7. DNA upload and analysis
8. Later sources: blood tests, journal, music, glucose

## Phase 2: iPhone app

- Reads Apple Health and syncs it to the Mac in the background, replacing Health Auto Export.
- Quick logging on the phone for everything under Manual capture.
- Entries are written to Apple Health where a matching type exists, so they are kept there permanently.
- Phone and Mac sync through **iCloud**.
- No charts or findings on the phone in this phase.

## Out of scope

- Medical diagnosis or advice
- Disease risk from DNA
- Sharing, social features, accounts
- iPad, web or Windows versions
- Charts and findings on the phone

## Things to check early

- **What Health Auto Export includes.** Merging and filtering depend on every record carrying its source app and device. If the export leaves these out or pre-merges data, the plan for phase 1 import needs to change.
- **Loading history.** Whether Health Auto Export can send years of past data in one go, or whether Apple's full export is needed once.
- **Screen Time.** Apple may not offer a supported way for a Mac app to read it.
- **DNA file coverage.** The file covers a fraction of the genome, so some variants the analysis wants will be missing. The app should say "not in your file" rather than guess.
- **Weather history.** Which provider gives past weather, air quality and pollen for London far enough back.

## Open questions

- App name.
- When the phone app exists, should entries made on the Mac in phase 1 be copied back into Apple Health? (Assumed yes.)
- How should weather be matched on days I'm away from home?
- Should data sync between more than one Mac?
- Which AI model provides the explanations?
