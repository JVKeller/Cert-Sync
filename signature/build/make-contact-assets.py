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
    "url":    "https://www.mahoutcomputer.com",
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


def smallest_decodable(png_path: Path) -> int | None:
    """
    Downsample the QR until it stops decoding. A QR that survives to N px in a
    clean resize needs headroom in the real world -- a phone camera at an angle,
    in poor light, is a good deal worse than this.
    """
    try:
        import cv2  # optional
    except ImportError:
        return None
    img = cv2.imread(str(png_path))
    det = cv2.QRCodeDetector()
    for px in range(32, 260, 2):
        small = cv2.resize(img, (px, px), interpolation=cv2.INTER_AREA)
        if det.detectAndDecode(small)[0]:
            return px
    return -1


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

    floor = smallest_decodable(png)
    if floor is None:
        print(f"{'':<22} display size {display_px}px  (install opencv-python-headless to verify)")
    elif floor < 0:
        print(f"{'':<22} !! did not decode at any tested size")
    else:
        margin = display_px - floor
        state = "ok" if margin >= 12 else ("tight" if margin >= 0 else "TOO SMALL")
        print(
            f"{'':<22} decodes down to {floor}px; displayed at {display_px}px "
            f"({margin:+d}px margin) [{state}]"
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
    emit(VCF_URL, "qr-url", "QR (hosted .vcf)", display_px=88)
    emit(mecard(), "qr-mecard", "QR (offline MECARD)", display_px=128)


if __name__ == "__main__":
    main()
