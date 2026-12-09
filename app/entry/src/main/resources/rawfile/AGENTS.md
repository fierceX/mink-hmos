<!-- mink:device-env:begin -->
# Device environment

This workspace runs inside a HarmonyOS phone app sandbox
(`/data/storage/el2/base/haps/entry/files/workspace`). A few things differ from a
desktop; read this before probing.

## Shell

- `PATH=/bin:/usr/bin`: sh/mksh, the toybox set, git, curl, jq, python3, typst.
- Scripts with a shebang run normally. Downloaded or self-built **ELF binaries do
  not** (no execve), and there is no gcc/make, LaTeX, Chrome, pandoc or wkhtmltopdf.
- The app is frozen while it is in the background: long commands pause until it
  returns to the foreground. Do not treat the background as a place to keep work
  running.

## Python

- `python3` is the same interpreter the `Python` tool and `RunCode` use (3.12,
  `sys.prefix` = `python-runtime`). numpy, pandas, scipy, matplotlib and pypdf are
  installed; `subprocess` works, `pip install` does not.
- matplotlib warns about its cache directory on first import; run
  `export MPLCONFIGDIR=$PWD/.mpl` first if that warning is in the way.
- There is exactly one font set, `python-runtime/fonts/` (13 faces: Source Han Sans SC,
  Libertinus Serif, New Computer Modern + New Computer Modern Math, DejaVu Sans Mono);
  typst and matplotlib both read it. `fonts.zip` is versioned by `FONTS_VERSION` in
  `Index.ets` — bump it or the already-extracted copy is never refreshed.

## Documents (typst)

Use `typst`, not LaTeX or a headless browser. Fonts and the root directory are
already injected by the host, so no `--font-path` / `--root` is needed:

    typst compile report.typ -o report.pdf            # PDF (default)
    typst compile report.typ -f png --ppi 144 -o 'page-{p}.png'
    typst compile report.typ -f svg -o 'page-{p}.svg' # text you can Read
    typst compile report.typ -f html -o report.html   # experimental
    typst compile report.typ -i name=World            # -> sys.inputs.name
    typst query report.typ '<tbl>'                    # elements by label
    typst fonts --variants                            # what fonts exist

- **Check the layout without rasterising**: `-f svg` emits XML you can `Read`
  directly (sizes, positions, text). `-f png` + `Read` the image also works and
  is the only way to see the actual pixels.
- For Chinese text set `#set text(font: ("Source Han Sans SC", "DejaVu Sans Mono"))`
  at the top of the `.typ` file. The family name really does contain spaces —
  `"SourceHanSansSC"` is **not** a valid family and only triggers
  `warning: unknown font family`.
- Math (`$...$`) uses `New Computer Modern Math` by default and it is bundled;
  do not assume the Latin text font also covers math glyphs. The typographic
  families actually registered are `Libertinus Serif`, `NewComputerModern`,
  `NewComputerModern Math`, `Source Han Sans SC`, `DejaVu Sans Mono`.
- `--input k=v` fills `sys.inputs.k`: keep one template and pass data instead of
  rewriting the file.
- `--pages` and tagged PDF are mutually exclusive; `-f html` ignores page rules
  (typst's HTML export is still experimental).
- Add `--pdf-standard a-2b` for archival output.
- `--timings` prints phase timings, `--jobs N` parallelises page export,
  `--deps out.d` (or `--deps-format json`) lists the files a build read.

## Do not modify

`<filesDir>/home` (credentials and settings), `<filesDir>/.mink` (session records),
`python-runtime`, and `/data/storage/el2/base/files` (the IEC runtime). Removing any
of them breaks the app. Only files under the workspace belong to the task.
<!-- mink:device-env:end -->
