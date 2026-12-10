# Chart-styling test (step 3a)

**Question:** how far can Swift Charts be pushed towards a richer look on the all-time heart rate chart before it stops being smooth, and what can't it do?

**Answer:** it can do a gradient fill, a heavier line with a soft glow, and animated range changes, at a cost of about 4–6 fps while zooming. It can't give a second y-scale, built-in zoom, or a gap in a line without extra work. Keep the standard style as the default; the rich style is in the Chart › Chart Style menu for comparison.

## What was tried

Both styles draw the same data: the usual-range band (13% opacity), the grey highs-and-lows band for readings, the line, the dashed overlay, and the pointer.

| | Standard | Rich |
|---|---|---|
| Line | 2 pt | 2.5 pt with a 5 pt glow (a shadow in the line's colour) |
| Fill under the line | none | gradient, 35% at the line to clear at the floor |
| Range change (7D…All) | eased, 0.45 s | same |

Range changes animate by moving the visible stretch frame by frame (a display-link driver eases the span on a log scale), not with SwiftUI's `withAnimation`. Swift Charts' own animation interpolates marks, which looks wrong when the data under them changes size on the way.

## Speed (M1 Pro, 60 Hz, real export: 1.3 million heart rate records)

Four 5-second runs, each alone and then with resting heart rate overlaid. Figures: frames a second, and the share of frames late.

| Run | Standard | Standard + overlay | Rich | Rich + overlay |
|---|---|---|---|---|
| Zoom in, all history to one day | 56 (5%) | 53 (11%) | 52 (11%) | 49 (15%) |
| Zoom out, one day to all history | 56 (5%) | 53 (11%) | 52 (12%) | 50 (16%) |
| Pan all history, 1 year in view | 56 (3%) | 52 (15%) | 52 (12%) | 49 (20%) |
| Pan 2 years, 30 days in view | 60 (0%) | 60 (0%) | 60 (0%) | 60 (0%) |

The median frame is 16.7 ms in every run. Data reads take at most about 20 ms and happen a few times a run. Repeat with `Seshat --bench-chart <file>`.

One hitch of about 0.2 s happens once, on the first pan through 2019–2020, in both styles. It isn't the events lane, a data read or CPU work (the profiler shows the main thread waiting); it hasn't been pinned down.

## What Swift Charts could do

- Vectorised `LinePlot` and `AreaPlot` (macOS 26) draw thousands of points a frame. Passing only the visible stretch, not all history, took zooming from 33–52 fps to 56–60.
- Gradients, opacity, dashes, and `.shadow` for glow all work on vectorised plots.
- `chartXScale(domain:)` driven from our own state gives full control of zoom and pan.

## What it couldn't do, and the workarounds

- **One y-scale per chart.** The overlay is mapped onto the main scale by hand, and its own axis labels are drawn on the leading side.
- **No zoom or pan gestures.** Pinch, drag and scroll are our own (`MagnifyGesture`, `DragGesture`, a scroll-wheel monitor).
- **Lines join across gaps.** A line with a month of missing data draws straight across it. Each stretch between gaps needs its own `series` value.
- **Series values are shared between marks.** Two area plots using the same series numbers are joined into odd diagonal shapes; each mark needs its own numbers.
- **Axis labels that change width make every frame relayout.** Fixed-width labels fixed this.
- **App Nap.** When the window isn't frontmost, macOS throttles the display link after about 25 s; the benchmark has to ask for an activity to stay at 60 fps.

## Decision

Keep Swift Charts. The standard style meets the smoothness check alone and with an overlay. The rich style looks better and is still usable, but its 49–52 fps while zooming is visibly less smooth, so it stays optional. If a later screen needs more (several y-scales, thousands of overlaid series), drawing the line with `Canvas` or Metal is the next step.
