#!/usr/bin/env python3
"""
Generate the contact assets used by the Mahout email signature:

  assets/jeff-keller.vcf      vCard 3.0 (the file the "Add to contacts" button serves)
  assets/qr-mecard.png/.svg   Offline QR: encodes the contact itself, works with no network
  assets/qr-url.png/.svg      Hosted QR: encodes the .vcf URL, lower density / crisper

Requires: segno (pure python, no native deps)  ->  pip install segno
Optional: opencv-python-headless, to verify each QR still decodes at the size
          the signature actually displays it. Skipped if not installed.

Edit CONTACT below and re-run. Nothing else in the signature needs regenerating.
"""

import segno
from pathlib import Path

# --------------------------------------------------------------------------
# The single source of truth for contact details.
# --------------------------------------------------------------------------
CONTACT = {
    "first":  "Jeff",
    "last":   "Keller",
    "org":    "Mahout Computer Services",
    "title":  "IT Administrator / Infrastructure",
    "tel":    "+17163200004",
    "email":  "jeff@mahoutcomputer.com",
    "url":    "https://mahoutcomputer.com",
}

# Where the .vcf will be hosted. Used as the payload for the URL-style QR.
# Keep it short -- every character raises the QR's module count.
VCF_URL = "https://mahoutcomputer.com/jk.vcf"

# QR rendering. Dark modules on a light tile: universally scannable.
# (Inverted QRs -- light modules on dark -- are rejected by some scanners.)
QR_DARK  = "#06080f"
QR_LIGHT = "#e2e8f0"
QR_SCALE = 8          # px per module in the PNG; displayed at ~1/3 size for retina
QR_BORDER = 2         # quiet zone, in modules (spec minimum is 4, 2 is safe on a light tile)

ASSETS = Path(__file__).resolve().parent.parent / "assets"


def vcard() -> str:
    """vCard 3.0 -- the most widely importable revision across iOS/Android/Outlook."""
    c = CONTACT
    return "\r\n".join([
        "BEGIN:VCARD",
        "VERSION:3.0",
        f"N:{c['last']};{c['first']};;;",
        f"FN:{c['first']} {c['last']}",
        f"ORG:{c['org']}",
        f"TITLE:{c['title']}",
        f"TEL;TYPE=CELL,VOICE:{c['tel']}",
        f"EMAIL;TYPE=INTERNET,WORK:{c['email']}",
        f"URL:{c['url']}",
        "END:VCARD",
        "",
    ])


def mecard() -> str:
    """MECARD -- ~40% denser than vCard for the same data, so the QR stays readable."""
    c = CONTACT
    return (
        f"MECARD:N:{c['last']},{c['first']};"
        f"ORG:{c['org']};"
        f"TEL:{c['tel']};"
        f"EMAIL:{c['email']};"
        f"URL:{c['url']};;"
    )


def safe_display_size(png_path: Path) -> int | None:
    """
    The size above which the code decodes at *every* size we test.

    Decoding is not monotonic in display size: a symbol can read at 116px, fail
    at 120 and 124, then read again at 128, because resampling beats against the
    module grid. So the first size that happens to decode is a misleading floor.
    What matters is where the failures stop -- above that, small rendering
    differences between clients cannot drop you into a dead band.
    """
    try:
        import cv2  # optional
    except ImportError:
        return None
    img = cv2.imread(str(png_path))
    det = cv2.QRCodeDetector()
    sizes = list(range(48, 260, 4))
    results = [(px, bool(det.detectAndDecode(
        cv2.resize(img, (px, px), interpolation=cv2.INTER_AREA))[0])) for px in sizes]
    last_fail = max((px for px, ok in results if not ok), default=None)
    if last_fail is None:
        return sizes[0]
    if last_fail == sizes[-1]:
        return -1
    return next(px for px, ok in results if px > last_fail)


def emit(payload: str, stem: str, label: str, display_px: int) -> None:
    qr = segno.make(payload, error="m")
    png = ASSETS / f"{stem}.png"
    svg = ASSETS / f"{stem}.svg"
    qr.save(png, scale=QR_SCALE, border=QR_BORDER, dark=QR_DARK, light=QR_LIGHT)
    qr.save(svg, scale=QR_SCALE, border=QR_BORDER, dark=QR_DARK, light=QR_LIGHT)

    modules = qr.symbol_size(scale=1, border=QR_BORDER)[0]
    print(
        f"{label:<22} version={qr.version:<3} {modules}x{modules} modules  "
        f"payload={len(payload):>3}ch  ->  {png.name} ({png.stat().st_size}B), "
        f"{svg.name} ({svg.stat().st_size}B)"
    )

    safe = safe_display_size(png)
    if safe is None:
        print(f"{'':<22} display size {display_px}px  (install opencv-python-headless to verify)")
    elif safe < 0:
        print(f"{'':<22} !! never decodes reliably at any tested size")
    else:
        margin = display_px - safe
        state = "ok" if margin >= 0 else "TOO SMALL"
        print(
            f"{'':<22} reliable from {safe}px up; displayed at {display_px}px "
            f"({margin:+d}px) [{state}]"
        )


def main() -> None:
    ASSETS.mkdir(parents=True, exist_ok=True)

    vcf = ASSETS / "jeff-keller.vcf"
    vcf.write_text(vcard(), encoding="utf-8")
    print(f"{'vCard':<22} {vcf.stat().st_size}B -> {vcf.name}")
    print()

    # Display sizes below must match the width/height on the <img> in the
    # signature. The URL payload is short, so its QR stays coarse and reads
    # small; MECARD carries the whole card and needs noticeably more room.
    # The signature ships the MECARD code: it carries the contact itself, so it
    # resolves with no network and nothing to publish first. The URL variant is
    # kept for anyone who would rather host the .vcf and scan straight to it.
    emit(mecard(), "qr-mecard", "QR (offline MECARD)", display_px=128)
    emit(VCF_URL, "qr-url", "QR (hosted .vcf)", display_px=88)


if __name__ == "__main__":
    main()
