#!/usr/bin/env python3
"""Build the presentation variants (.odp, and PDF) from the Markdown.

Usage: presentation.py --stamp TEXT [--date TEXT] [--suffix TEXT] [--pdf DIR] <slides.md> <odp-dir>

Every Impress template next to the Markdown, template-<n>.otp, is a
variant: 0 has no branding, 1 the Cloud Consultancies brand; a new variant
needs only a new template. The content is the same in all of them. Variant
<n> is written to <odp-dir>/demo-ota-presentation_<n><suffix>.odp; with
--pdf it is also exported to DIR/demo-ota-presentation_<n><suffix>.pdf by
LibreOffice, run headless (`soffice`, or `libreoffice` as the snap names it).

--stamp puts TEXT in the template's footer field: the release tag in a
release, the build stamp of the commit when built locally. --date puts TEXT
in its date field, as fixed text; by default the committer date of HEAD in
UTC, e.g. "December 15, 2026". The template decides which slides show the
two fields (today: the title slide). Each PDF's first page is checked for
both (pdftotext, poppler-utils).

The Markdown format is described at the top of docs/presentation/demo-ota.md:
`#` title slide, `##` section slide, `###` general slide, `- ` bullets (two
spaces indent a sub-point), `![alt](path.svg)` a diagram (shown as large
as fits), `![alt](path.png){width=3cm}` a picture (SVG or PNG) of that width
(several are stacked), `Notes:`
speaker notes. **bold** and `code` are kept; HTML comments are skipped.

The template's three master pages (Front page, Section, General) and its
presentation styles are used as they are; only the slides are replaced.
Standard library only, so it runs anywhere make does. The output is
reproducible: fixed zip timestamps and a fixed file order.
"""

import datetime
import glob
import html
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

# Positions in cm on the template's 28 x 15.75 cm page, as on its sample slides.
BODY_X, BODY_Y, BODY_W, BODY_H = 2.0, 3.9, 24.0, 9.7
IMG_TOP, IMG_BOTTOM = 3.7, 14.2          # leave the page number free
SPLIT_TEXT_W, SPLIT_GAP = 10.0, 0.6      # bullets left, diagram right
# Every slide uses the template's footer and date fields; the template's
# page styles decide on which slides they show
FIELDS = ' presentation:use-footer-name="ftr1" presentation:use-date-time-name="dtd1"'

EXTRA_STYLES = (
    '<style:style style:name="T1" style:family="text">'
    '<style:text-properties fo:font-weight="bold" style:font-weight-asian="bold"'
    ' style:font-weight-complex="bold"/></style:style>'
    '<style:style style:name="T2" style:family="text">'
    '<style:text-properties style:font-name="Liberation Mono"'
    ' fo:font-family="&apos;Liberation Mono&apos;" style:font-family-generic="modern"'
    ' style:font-pitch="fixed" fo:font-size="90%"/></style:style>'
    '<style:style style:name="gr2" style:family="graphic">'
    '<style:graphic-properties draw:stroke="none" draw:fill="none"'
    ' style:protect="size" loext:decorative="false"/></style:style>'
)


class Slide:
    def __init__(self, level, title):
        self.level = level          # 1 title, 2 section, 3 general
        self.title = title
        self.lines = []             # subtitle lines (levels 1 and 2)
        self.bullets = []           # (depth, text)
        self.images = []            # (alt, path, width in cm or None)
        self.notes = []


def parse(md_path):
    text = open(md_path, encoding="utf-8").read()
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    slides, cur, in_notes = [], None, False
    for raw in text.splitlines():
        m = re.match(r"^(#{1,3}) (.+)$", raw)
        if m:
            cur = Slide(len(m.group(1)), m.group(2).strip())
            slides.append(cur)
            in_notes = False
            continue
        if cur is None or not raw.strip():
            continue
        if raw.startswith("Notes:"):
            in_notes = True
            raw = raw[len("Notes:"):]
        if in_notes:
            cur.notes.append(raw.strip())
            continue
        m = re.match(r"^!\[([^\]]*)\]\(([^)]+)\)(?:\{width=([\d.]+)cm\})?$", raw.strip())
        if m:
            width = float(m.group(3)) if m.group(3) else None
            cur.images.append((m.group(1), os.path.join(os.path.dirname(md_path), m.group(2)), width))
            if len(cur.images) > 1 and not all(i[2] for i in cur.images):
                sys.exit(f"{cur.title}: a diagram (no width) must be the slide's only picture")
            continue
        m = re.match(r"^( *)- (.+)$", raw)
        if m:
            cur.bullets.append([len(m.group(1)) // 2, m.group(2).strip()])
            continue
        if raw.startswith("  ") and cur.bullets:     # wrapped bullet line
            cur.bullets[-1][1] += " " + raw.strip()
            continue
        if raw.lstrip().startswith("|"):
            sys.exit(f"{cur.title}: tables are not supported, use bullets")
        cur.lines.append(raw.strip())
    if not slides or slides[0].level != 1:
        sys.exit("the first slide must be the title slide (#)")
    return slides


def inline(text):
    """Markdown **bold** and `code` to ODF spans; everything else escaped."""
    out = []
    for part in re.split(r"(\*\*[^*]+\*\*|`[^`]+`)", text):
        if part.startswith("**") and part.endswith("**") and len(part) > 4:
            out.append(f'<text:span text:style-name="T1">{html.escape(part[2:-2], quote=False)}</text:span>')
        elif part.startswith("`") and part.endswith("`") and len(part) > 2:
            out.append(f'<text:span text:style-name="T2">{html.escape(part[1:-1], quote=False)}</text:span>')
        else:
            out.append(html.escape(part, quote=False))
    return "".join(out)


def bullet_list(bullets):
    """Nested <text:list> from (depth, text) items."""
    out, depth = ['<text:list text:style-name="L3">'], 0
    for i, (d, t) in enumerate(bullets):
        if d > depth + 1 or (i == 0 and d):
            sys.exit(f"bullet nested too deep: {t}")
        if d > depth:
            out[-1] = out[-1].removesuffix("</text:list-item>")
            out.append("<text:list>")
        while d < depth:
            out.append("</text:list></text:list-item>")
            depth -= 1
        depth = d
        out.append(f"<text:list-item><text:p>{inline(t)}</text:p></text:list-item>")
    while depth:
        out.append("</text:list></text:list-item>")
        depth -= 1
    out.append("</text:list>")
    return "".join(out)


MIME = {".svg": "image/svg+xml", ".png": "image/png"}


def mime(path):
    ext = os.path.splitext(path)[1].lower()
    if ext not in MIME:
        sys.exit(f"{path}: only SVG and PNG pictures are supported")
    return MIME[ext]


def image_size(path):
    """Width and height in pixels (PNG) or user units (SVG); only the ratio counts."""
    if mime(path) == "image/png":
        head = open(path, "rb").read(24)
        return int.from_bytes(head[16:20], "big"), int.from_bytes(head[20:24], "big")
    svg = re.search(r"<svg\b[^>]*>", open(path, encoding="utf-8").read()).group(0)
    w = re.search(r'\bwidth="([\d.]+)', svg)
    h = re.search(r'\bheight="([\d.]+)', svg)
    return float(w.group(1)), float(h.group(1))


def fit(path, x, y, w, h):
    """The largest box with the image's aspect ratio, centred in (x, y, w, h)."""
    iw, ih = image_size(path)
    scale = min(w / iw, h / ih)
    fw, fh = iw * scale, ih * scale
    return x + (w - fw) / 2, y + (h - fh) / 2, fw, fh


def frame(style, cls, x, y, w, h, body, text_style=None):
    ts = f' draw:text-style-name="{text_style}"' if text_style else ""
    return (f'<draw:frame presentation:style-name="{style}"{ts} draw:layer="layout"'
            f' svg:width="{w:.3f}cm" svg:height="{h:.3f}cm" svg:x="{x:.3f}cm" svg:y="{y:.3f}cm"'
            f' presentation:class="{cls}"><draw:text-box>{body}</draw:text-box></draw:frame>')


def paragraphs(lines):
    return "".join(f"<text:p>{inline(l)}</text:p>" for l in lines)


def notes(n, style, lines):
    text = " ".join(lines)
    body = f"<text:p>{inline(text)}</text:p>" if text else ""
    return ('<presentation:notes draw:style-name="dp2">'
            '<draw:page-thumbnail draw:style-name="gr1" draw:layer="layout" svg:width="19.798cm"'
            ' svg:height="11.136cm" svg:x="0.6cm" svg:y="2.257cm"'
            f' draw:page-number="{n}" presentation:class="page"/>'
            f'<draw:frame presentation:style-name="{style}" draw:text-style-name="P1" draw:layer="layout"'
            ' svg:width="16.799cm" svg:height="13.364cm" svg:x="2.1cm" svg:y="14.107cm"'
            f' presentation:class="notes"><draw:text-box>{body}</draw:text-box></draw:frame>'
            '</presentation:notes>')


def page(n, s, pictures):
    if s.level == 1:
        return (f'<draw:page draw:name="page{n}" draw:style-name="dp1" draw:master-page-name="Front_20_page"{FIELDS}'
                ' presentation:presentation-page-layout-name="AL1T0">'
                + frame("pr1", "title", 2, 3.2, 22, 6.2, paragraphs([s.title]))
                + frame("pr2", "subtitle", 2, 10.3, 22, 2.4, paragraphs(s.lines), "P1")
                + notes(n, "pr3", s.notes) + "</draw:page>")
    if s.level == 2:
        return (f'<draw:page draw:name="page{n}" draw:style-name="dp3" draw:master-page-name="Section"{FIELDS}'
                ' presentation:presentation-page-layout-name="AL1T0">'
                + frame("pr4", "title", 3, 3.2, 21, 5.8, paragraphs([s.title]))
                + frame("pr5", "subtitle", 3, 9.9, 21, 2.4, paragraphs(s.lines), "P1")
                + notes(n, "pr6", s.notes) + "</draw:page>")
    if s.lines:
        sys.exit(f"{s.title}: text on a general slide must be bullets")
    parts = [f'<draw:page draw:name="page{n}" draw:style-name="dp3" draw:master-page-name="General"{FIELDS}'
             ' presentation:presentation-page-layout-name="AL2T1">',
             frame("pr7", "title", 2, 0.9, 24, 2.3, paragraphs([s.title]))]
    # Bullets beside a diagram get SPLIT_TEXT_W; beside pictures of a set
    # width (a logo, screenshots), all the width the widest leaves. Pictures
    # of a set width are stacked in their column, centred.
    width = max((i[2] for i in s.images), default=None) if s.images else None
    if not s.images:
        text_w = BODY_W
    elif width:
        text_w = BODY_W - width - 2 * SPLIT_GAP
    else:
        text_w = SPLIT_TEXT_W
    col_x, col_w = BODY_X, BODY_W
    if s.bullets:
        parts.append(frame("pr8", "outline", BODY_X, BODY_Y, text_w, BODY_H, bullet_list(s.bullets)))
        col_x, col_w = BODY_X + text_w + SPLIT_GAP, BODY_W - text_w - SPLIT_GAP
    if width:
        sizes = [(w, w * image_size(p)[1] / image_size(p)[0]) for _, p, w in s.images]
        y = BODY_Y + (BODY_H - sum(h for _, h in sizes) - SPLIT_GAP * (len(sizes) - 1)) / 2
        boxes = []
        for w, h in sizes:
            boxes.append((col_x + (col_w - w) / 2, y, w, h))
            y += h + SPLIT_GAP
    elif s.images:
        boxes = [fit(s.images[0][1], col_x, IMG_TOP, col_w, IMG_BOTTOM - IMG_TOP)]
    for (alt, path, _), (x, y, w, h) in zip(s.images, boxes if s.images else []):
        name = "Pictures/" + os.path.basename(path)
        pictures[name] = path
        parts.append(f'<draw:frame draw:style-name="gr2" draw:layer="layout" svg:width="{w:.3f}cm"'
                     f' svg:height="{h:.3f}cm" svg:x="{x:.3f}cm" svg:y="{y:.3f}cm">'
                     f'<draw:image xlink:href="{name}" xlink:type="simple" xlink:show="embed"'
                     f' xlink:actuate="onLoad" draw:mime-type="{mime(path)}"><text:p/></draw:image>'
                     f'<svg:title>{html.escape(alt, quote=False)}</svg:title></draw:frame>')
    parts.append(notes(n, "pr9", s.notes) + "</draw:page>")
    return "".join(parts)


def export_pdf(odp, pdf):
    soffice = shutil.which("soffice") or shutil.which("libreoffice")
    if not soffice:
        sys.exit("LibreOffice not found (soffice or libreoffice): install it")
    # The snap cannot write to /tmp: convert into the PDF's own directory
    outdir = os.path.dirname(os.path.abspath(pdf))
    with tempfile.TemporaryDirectory(dir=outdir) as tmp:
        subprocess.run([soffice, "--headless", "--convert-to", "pdf", "--outdir", tmp,
                        os.path.abspath(odp)], check=True, stdout=subprocess.DEVNULL)
        made = os.path.join(tmp, os.path.splitext(os.path.basename(odp))[0] + ".pdf")
        if not os.path.getsize(made):
            sys.exit("LibreOffice wrote no PDF")
        os.replace(made, pdf)
    print(f"{pdf}: exported by {os.path.basename(soffice)}")


def fields(content, stamp, date):
    """Set the template's footer field to the stamp and its date field to
    the date, as fixed text (the template has the date of the export)."""
    content, n = re.subn(r"<presentation:(footer|date-time)-decl\b[^>]*?(?:/>|>[^<]*</presentation:\1-decl>)",
                         "", content)
    if n != 2:
        sys.exit("template: expected one footer and one date field declaration")
    decls = ('<presentation:footer-decl presentation:name="ftr1">'
             f'{html.escape(stamp, quote=False)}</presentation:footer-decl>'
             '<presentation:date-time-decl presentation:name="dtd1" presentation:source="fixed">'
             f'{html.escape(date, quote=False)}</presentation:date-time-decl>')
    return content.replace("<office:presentation>", "<office:presentation>" + decls, 1)


def commit_date(md_path):
    """The committer date of HEAD in UTC, e.g. "December 15, 2026"."""
    out = subprocess.run(["git", "-C", os.path.dirname(os.path.abspath(md_path)), "log", "-1", "--format=%ct"],
                         check=True, capture_output=True, text=True).stdout
    d = datetime.datetime.fromtimestamp(int(out), datetime.timezone.utc)
    return f"{d:%B} {d.day}, {d.year}"     # %B in English: Python starts in the C locale


def check_pdf(pdf, stamp, date):
    """The PDF's first page (the title slide) shows the stamp and the date."""
    if not shutil.which("pdftotext"):
        sys.exit("pdftotext not found: install poppler-utils")
    text = subprocess.run(["pdftotext", "-f", "1", "-l", "1", pdf, "-"],
                          check=True, capture_output=True, text=True).stdout
    text = " ".join(text.split())
    for want in (stamp, date):
        if want not in text:
            sys.exit(f"{pdf}: the title slide does not show '{want}'")
    if "Version 1.0" in text:
        sys.exit(f"{pdf}: the title slide still shows the template's 'Version 1.0'")


def build(slides, template, out, stamp, date):
    tpl = zipfile.ZipFile(template)
    content = fields(tpl.read("content.xml").decode("utf-8"), stamp, date)
    pictures = {}
    pages = "".join(page(n, s, pictures) for n, s in enumerate(slides, 1))
    content = content.replace("</office:automatic-styles>", EXTRA_STYLES + "</office:automatic-styles>", 1)
    start = content.index("<draw:page ")
    end = content.index("<presentation:settings")
    content = content[:start] + pages + content[end:]

    manifest = tpl.read("META-INF/manifest.xml").decode("utf-8")
    manifest = manifest.replace("presentation-template", "presentation")
    manifest = re.sub(r'\s*<manifest:file-entry manifest:full-path="Thumbnails/[^>]*/>', "", manifest)
    entries = "".join(f'\n <manifest:file-entry manifest:full-path="{p}" manifest:media-type="{mime(p)}"/>'
                      for p in sorted(pictures))
    manifest = manifest.replace("</manifest:manifest>", entries.lstrip("\n") + "\n</manifest:manifest>")

    files = {"mimetype": b"application/vnd.oasis.opendocument.presentation",
             "content.xml": content.encode("utf-8"),
             "META-INF/manifest.xml": manifest.encode("utf-8")}
    for info in tpl.infolist():
        n = info.filename
        if n not in files and not n.startswith("Thumbnails/"):
            files[n] = tpl.read(n)
    for name, path in sorted(pictures.items()):
        files[name] = open(path, "rb").read()

    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    tmp = out + ".tmp"
    with zipfile.ZipFile(tmp, "w") as z:
        for i, (name, data) in enumerate(files.items()):
            zi = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_STORED if i == 0 else zipfile.ZIP_DEFLATED
            zi.external_attr = (0o40755 << 16 | 0x10) if name.endswith("/") else 0o644 << 16
            z.writestr(zi, data)
    os.replace(tmp, out)
    print(f"{out}: {len(slides)} slides, {len(pictures)} pictures")


def variants(md_path):
    """{n: path} of the templates template-<n>.otp next to the Markdown."""
    found = {}
    for path in glob.glob(os.path.join(os.path.dirname(os.path.abspath(md_path)), "template*.otp")):
        m = re.fullmatch(r"template-(\d+)\.otp", os.path.basename(path))
        if not m:
            sys.exit(f"{path}: name a template template-<n>.otp")
        found[int(m.group(1))] = path
    if not found:
        sys.exit(f"no template-<n>.otp next to {md_path}")
    return dict(sorted(found.items()))


def main(md_path, odp_dir, stamp, date=None, suffix="", pdf=None):
    slides = parse(md_path)
    date = date or commit_date(md_path)
    if pdf:
        os.makedirs(pdf, exist_ok=True)
    for n, template in variants(md_path).items():
        name = f"demo-ota-presentation_{n}{suffix}"
        odp = os.path.join(odp_dir, name + ".odp")
        build(slides, template, odp, stamp, date)
        if pdf:
            out = os.path.join(pdf, name + ".pdf")
            export_pdf(odp, out)
            check_pdf(out, stamp, date)


if __name__ == "__main__":
    args, opts = sys.argv[1:], {}
    while args[:1] in (["--stamp"], ["--date"], ["--suffix"], ["--pdf"]) and len(args) > 1:
        opts[args[0][2:]], args = args[1], args[2:]
    if len(args) != 2 or not opts.get("stamp"):
        sys.exit(__doc__)
    main(*args, **opts)
