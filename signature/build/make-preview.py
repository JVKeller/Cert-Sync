#!/usr/bin/env python3
"""
Build signature/preview.html from the signature sources.

The preview renders each signature in its own iframe so that one panel's
<style> block cannot reach another - which is the whole point, since one of
the panels is "what this looks like after Gmail strips the <style> block".

    python3 signature/build/make-preview.py

Open the result in a browser. It is a local development aid; it is not part
of the signature and never gets pasted into a mail client.
"""

import base64
import html
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_FULL_RAW = (ROOT / "mahout-signature.html").read_text(encoding="utf-8")
REPLY = (ROOT / "mahout-signature-reply.html").read_text(encoding="utf-8")

LOCAL_IMG = re.compile(r'src="https://[^"]*/(qr-url\.png|qr-mecard\.png|mark-gyro\.png)"')
STYLE_BLOCK = re.compile(r"^\s*<style>.*?^\s*</style>", re.DOTALL | re.MULTILINE)
DETAILS_TAGS = re.compile(r"</?(?:details|summary)\b[^>]*>")


def inline_qr(markup: str) -> str:
    """
    Preview only. The real signature points at hosted PNGs because mail
    clients do not render data: URIs in images. Here we inline the local
    files so the panels show the real artwork, not broken-image icons.
    """
    def swap(m):
        png = ROOT / "assets" / m.group(1)
        if not png.exists():
            return m.group(0)
        b64 = base64.b64encode(png.read_bytes()).decode()
        return f'src="data:image/png;base64,{b64}"'

    return LOCAL_IMG.sub(swap, markup)
MSO_ONLY = re.compile(r"<!--\[if mso\]>.*?<!\[endif\]-->", re.DOTALL)
NON_MSO_OPEN = re.compile(r"<!--\[if !mso\]><!-->")
NON_MSO_CLOSE = re.compile(r"<!--<!\[endif\]-->")


def strip_style(markup: str) -> str:
    """Keep the inline styles, drop the style element. What Gmail's composer does."""
    return STYLE_BLOCK.sub("    <!-- styling element removed by client -->", markup)


def as_gmail(markup: str) -> str:
    """
    Gmail: no style element, and details/summary are not on its tag allowlist -
    the tags go, the text inside them stays. So the disclaimer un-folds rather
    than disappearing, which is the behaviour we want from a legal notice.
    """
    return DETAILS_TAGS.sub("", strip_style(markup))


def as_word_engine(markup: str) -> str:
    """
    Approximate Outlook-on-Windows: no <style>, MSO conditionals taken, the
    !mso branch dropped, and no radius / shadow / gradient / svg.
    Close enough to catch a signature that goes unreadable there.
    """
    markup = DETAILS_TAGS.sub("", strip_style(markup))  # Word has no <details> either
    # Take the mso branch, drop the non-mso branch.
    markup = re.sub(
        r"<!--\[if !mso\]><!-->.*?<!--<!\[endif\]-->", "", markup, flags=re.DOTALL
    )
    markup = markup.replace("<!--[if mso]>", "").replace("<![endif]-->", "")
    # Word ignores these outright.
    markup = re.sub(r"border-radius:[^;\"]*;?", "", markup)
    markup = re.sub(r"box-shadow:[^;\"]*;?", "", markup)
    markup = re.sub(r"background-image:\s*radial-gradient\([^)]*\);?", "", markup)
    markup = re.sub(r"<svg.*?</svg>", "", markup, flags=re.DOTALL)
    return markup


FULL = inline_qr(_FULL_RAW)

PANELS = [
    ("Modern client &mdash; light UI", "#ffffff", 660,
     "Apple Mail, Outlook.com, Thunderbird. Everything on.", FULL),
    ("Modern client &mdash; dark UI", "#1c1c1e", 660,
     "Same markup. The card is dark by intent, so it does not fight the client.", FULL),
    ("Gmail &mdash; &lt;style&gt; stripped", "#ffffff", 660,
     "No hover, no motion, no collapse, no stacking. Still complete and legible &mdash; "
     "the disclaimer simply shows in full rather than folded away.", as_gmail(FULL)),
    ("Outlook / Windows (Word engine)", "#ffffff", 660,
     "No SVG, radius, shadow or gradient; the logo falls back to a raster. The "
     "buttons show as bare text here because a browser cannot draw VML &mdash; in "
     "Outlook itself they are rounded filled rectangles.",
     as_word_engine(FULL)),
    ("Narrow viewport &mdash; 380px", "#ffffff", 380,
     "Columns stack. The QR drops under the contact block.", FULL),
    ("Compact reply signature", "#ffffff", 660,
     "For replies and forwards further down a thread.", REPLY),
]

FRAME = """<!doctype html><html><head><meta charset="utf-8">
<style>html,body{{margin:0;padding:0;background:{bg};}}</style>
</head><body>{body}</body></html>"""


def build() -> str:
    cards = []
    for title, bg, width, note, markup in PANELS:
        doc = FRAME.format(bg=bg, body=markup)
        cards.append(f"""
    <section class="panel">
      <h2>{title}</h2>
      <p class="note">{note}</p>
      <iframe title="{re.sub('<[^>]+>', '', title)}" style="width:{width}px"
              srcdoc="{html.escape(doc, quote=True)}"></iframe>
    </section>""")

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Mahout signature &mdash; render matrix</title>
<style>
  body {{ margin:0; padding:32px 24px 64px; background:#f1f5f9; color:#0f172a;
         font:14px/1.5 -apple-system,BlinkMacSystemFont,'Segoe UI',Arial,sans-serif; }}
  header {{ max-width:760px; margin:0 auto 32px; }}
  h1 {{ font-size:22px; margin:0 0 6px; letter-spacing:-0.4px; }}
  header p {{ margin:0; color:#475569; }}
  .panel {{ max-width:760px; margin:0 auto 28px; background:#fff; border:1px solid #cbd5e1;
            border-radius:10px; padding:18px 20px 20px; }}
  h2 {{ font:700 12px/1.4 ui-monospace,SFMono-Regular,Consolas,monospace;
        letter-spacing:.8px; text-transform:uppercase; color:#0f172a; margin:0 0 4px; }}
  .note {{ margin:0 0 14px; font-size:12.5px; color:#64748b; }}
  iframe {{ border:1px solid #e2e8f0; border-radius:6px; height:340px; display:block; background:#fff; }}
</style>
</head>
<body>
<header>
  <h1>Mahout signature &mdash; render matrix</h1>
  <p>Generated by <code>signature/build/make-preview.py</code>. Each panel is a
     sandboxed iframe, so a panel that has had its <code>&lt;style&gt;</code>
     removed really is without it.</p>
</header>
{"".join(cards)}
</body>
</html>
"""


if __name__ == "__main__":
    out = ROOT / "preview.html"
    out.write_text(build(), encoding="utf-8")
    print(f"wrote {out}  ({out.stat().st_size}B, {len(PANELS)} panels)")
