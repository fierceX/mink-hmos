# 设备环境

这个工作区跑在 HarmonyOS 手机上的应用进程里，和桌面有几处不同：

- **没有 `execve`**：`Bash` 只能跑随包的命令（sh/mksh、toybox 全家桶、git、curl、
  jq、bc、typst…）。不能编译或执行任意可执行文件，也没有 LaTeX、Chrome、
  pandoc、wkhtmltopdf。
- **Python 只有进程内嵌的那一个**：用 `Python` 工具或 `RunCode`，**不要**在 `Bash`
  里调 `python3`（设备上它指向一个不存在的 runner socket，直接 127）。三方包来自
  随包的 site-packages（numpy / pandas / scipy / matplotlib / pypdf …），
  `pip install` 不可用。
- **字体只有一份**：`python-runtime/fonts/`（思源黑体 Source Han Sans SC +
  DejaVu Sans Mono），typst 与 matplotlib 共用。

## 生成 PDF

用 `typst`，不要用 LaTeX 或 headless 浏览器：

```bash
typst compile 报告.typ -o 报告.pdf
typst compile 报告.typ -f png --ppi 144 -o 'page-{p}.png'
typst fonts
```

- 字体与根目录已经默认好（宿主注入了 `MINK_FONTS_DIR`），不需要每次传
  `--font-path` / `--root`。
- 中文文档在 `.typ` 顶部写
  `#set text(font: ("Source Han Sans SC", "DejaVu Sans Mono"))`，
  否则代码块会用比例字体，行内代码会挤在一起。
- 想确认排版：先 `-f png` 出图，再用 `Read` 看图片，比反复猜 `.typ` 快。
- 需要归档/打印合规：加 `--pdf-standard a-2b`。注意 `--pages` 与 tagged PDF 互斥，
  指定页范围时不再输出带标签的 PDF。
- 一次编译很大的文档会顶到命令超时：分章写，再按需用 `pypdf` 合并。
