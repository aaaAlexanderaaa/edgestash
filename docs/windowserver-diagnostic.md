# Record an EdgeStash performance problem

1. In the EdgeStash menu, choose **Start Performance Recording**. Keep using your Mac normally. Recording runs for up to one hour and can finish sooner if it detects sustained WindowServer CPU usage or a gap in observations.
2. When you want the report, choose **Stop and Save Report…**. If recording has already finished, choose **Save Last Performance Report…** instead. Pick a location in the save dialog. The single Markdown file is all you need to share.

If the menu bar icon is hidden, reopen EdgeStash from Finder and use the same controls in **Settings → System**. Recording starts only when you ask. It does not pause EdgeStash, request Screen Recording access, read window or keyboard content, or upload anything.

## Read the report

100% CPU means one CPU core, not the whole Mac. The report distinguishes sustained WindowServer CPU from time when the observer could not sample. A gap does not establish that the desktop froze, and the two processes' CPU readings do not tell you what caused the compositor to work. An incomplete or quiet recording does not rule out a stall.

## Advanced: compare a repeatable high-load scene

For sustained load, developers can compare the same scene before, during and after a short EdgeStash pause. Keep windows stashed, leave the mouse and keyboard alone, and keep displays, Spaces and playback unchanged. With Apple Command Line Tools, run:

```sh
./scripts/diagnose-windowserver.sh --pause-engine
```

The three phases last 12 seconds each by default. Stash controls are temporarily unavailable during the pause; the script resumes the original process. Start with `comparison.md`. If process identity or measurement coverage is insufficient, the report says so. The raw `EdgeStash.sample.txt` may include local paths and need not be shared.

- Run `./scripts/diagnose-windowserver.sh --help` for the standalone watch and timing controls. Its `report.md` and detailed `samples.jsonl` stay in the local output directory. For an occasional stall, the ordinary app's **Start Performance Recording** is enough.
- To package the optional standalone tools, run `./scripts/stage-windowserver-diagnostic.sh`. In the extracted developer kit, **Run Diagnostic.command** performs the pause comparison and an occlusion probe; **Watch for Incident.command** only watches. The optional `--occlusion-probe` manipulates its own temporary window, not the user's windows.
- Vary one condition per comparison: outer versus shared edge, stash count, or display configuration. Quitting EdgeStash restores window geometry, so it is not equivalent to pausing. If more evidence is needed, use Activity Monitor’s **Sample Process** on WindowServer while the problem is visible. Keep the raw sample private; do not quit or force-quit WindowServer.
