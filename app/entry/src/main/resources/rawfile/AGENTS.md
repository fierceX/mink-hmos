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
- There is exactly one font set, `python-runtime/fonts/` (Source Han Sans SC and
  DejaVu Sans Mono); typst and matplotlib both read it.

## PDF

Use `typst`, not LaTeX or a headless browser. Fonts and the root directory are
already injected by the host, so no `--font-path` / `--root` is needed:

    typst compile report.typ -o report.pdf
    typst compile report.typ -f png --ppi 144 -o 'page-{p}.png'

- For Chinese text set `#set text(font: ("Source Han Sans SC", "DejaVu Sans Mono"))`
  at the top of the `.typ` file.
- Render to PNG and `Read` the image to check the layout; faster than guessing.
- Add `--pdf-standard a-2b` for archival output. `--pages` and tagged PDF are
  mutually exclusive.

## Do not modify

`<filesDir>/home` (credentials and settings), `<filesDir>/.mink` (session records),
`python-runtime`, and `/data/storage/el2/base/files` (the IEC runtime). Removing any
of them breaks the app. Only files under the workspace belong to the task.
<!-- mink:device-env:end -->
