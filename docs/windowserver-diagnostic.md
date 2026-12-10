# Record an EdgeStash performance problem

1. In the EdgeStash menu, choose **Start Performance Recording**. Keep using your Mac normally. Recording runs for up to one hour and can finish sooner if it detects sustained WindowServer CPU usage or a gap in observations.
2. When you want the report, choose **Stop and Save Report…**. If recording has already finished, choose **Save Last Performance Report…** instead. Pick a location in the save dialog. The single Markdown file is all you need to share.

If the menu bar icon is hidden, reopen EdgeStash from Finder and use the same controls in **Settings → System**. Recording runs locally only when started, without pausing EdgeStash or reading window or keyboard content.

## Read the report

100% CPU equals one CPU core. The report separates sustained WindowServer CPU from sampling gaps, and lists WindowServer and EdgeStash CPU side by side.

## Advanced: compare a repeatable high-load scene

For sustained load, developers can compare the same scene before, during and after a short EdgeStash pause. Keep windows stashed, leave the mouse and keyboard alone, and keep displays, Spaces and playback unchanged. With Apple Command Line Tools, run:

```sh
./scripts/diagnose-windowserver.sh --pause-engine
```

The three phases last 12 seconds each by default. Stash controls are temporarily unavailable during the pause; the script resumes the original process. Start with `comparison.md`. If process identity or measurement coverage is insufficient, the report says so. The raw `EdgeStash.sample.txt` may include local paths and need not be shared.

- Run `./scripts/diagnose-windowserver.sh --help` for the standalone watch and timing controls. Its `report.md` and detailed `samples.jsonl` stay in the local output directory. For an occasional stall, the ordinary app's **Start Performance Recording** is enough.
- To package the optional standalone tools, run `./scripts/stage-windowserver-diagnostic.sh`. In the extracted developer kit, **Run Diagnostic.command** performs the pause comparison and an occlusion probe; **Watch for Incident.command** only watches. The optional `--occlusion-probe` tests its own temporary window.
- Vary one condition per comparison: outer versus shared edge, stash count, or display configuration. Pause rather than quit when comparing, because quitting EdgeStash restores stashed windows. If more detail is needed, use Activity Monitor’s **Sample Process** on WindowServer while the problem is visible. Keep the raw sample private; do not quit or force-quit WindowServer.
