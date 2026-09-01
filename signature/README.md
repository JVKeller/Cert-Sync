# Mahout email signature

A dark, technical signature card for **Jeff Keller / Mahout Computer Services**
that is built to survive real mail clients rather than to demo in a browser.

```
signature/
├── mahout-signature.html        the signature (paste this one)
├── mahout-signature-reply.html  compact variant for replies and forwards
├── preview.html                 generated render matrix, open it in a browser
├── assets/
│   ├── jeff-keller.vcf          contact card served by "Add to contacts"
│   ├── qr-url.png / .svg        QR pointing at the .vcf   (default, 88px)
│   ├── qr-mecard.png / .svg     QR carrying the contact itself (offline, 128px)
│   └── mark-gyro.png            raster of the logo, for Outlook
└── build/
    ├── make-contact-assets.py   regenerates the vCard and both QRs
    └── make-preview.py          regenerates preview.html
```

---

## 1. The constraint nobody designs around

An email signature is not a web page. It is a fragment pasted into a compose
window, then rewritten by a sanitizer, then rendered by an engine that may be
Microsoft Word. The three big engines disagree about almost everything:

- **Gmail** drops the `<style>` element outright when you paste into the
  signature box. Inline styles survive; everything else does not. It also
  removes tags outside its allowlist — `<input>`, `<details>`, `<svg>`, `<form>` —
  **including their attributes**, while keeping the text inside them.
- **Outlook on Windows** renders through Word. No SVG, no `border-radius`, no
  `box-shadow`, no gradients, no `max-width`, no animation, no `<details>`.
- **Apple Mail / iOS Mail** is a real WebKit and runs nearly everything.

So the signature is written in three layers, and each one is allowed to fail:

| Layer | Carries | Lost when |
|---|---|---|
| Inline styles | Every colour, size, border and background that matters | never |
| Style element | Hover, motion, dark-mode defence, stacking, collapse | Gmail paste |
| MSO conditionals | Flat card, VML buttons, raster logo | non-Outlook (by design) |

Nothing load-bearing lives above the first layer. `preview.html` renders each
failure mode side by side so this is checkable rather than hopeful.

---

## 2. What changed from the first draft, and why

The original concept had a hidden checkbox driving a ten-second self-destruct
animation on the legal disclaimer. Four problems, in rising order of severity:

1. **It could not run.** The checkbox hack needs `<input>`, an `id`, a sibling
   combinator and a `<style>` element to all survive together. That happens in
   Apple Mail and essentially nowhere else. Gmail strips the input, Outlook
   strips the lot.
2. **Where it failed, it failed closed.** The disclaimer pane started at
   `max-height: 0` inline. Strip the CSS that opens it and the confidentiality
   notice is not collapsed — it is *unreachable*, present in the source and
   invisible to the reader.
3. **Where it worked, it hid the disclaimer on a timer.** The pane animated
   back to `max-height: 0` after ten seconds — a re-collapse, not a deletion;
   the text stayed in the message. Worth doing properly rather than dropping,
   and it is back (see §3), fixed so that the collapse is a fold the reader can
   undo rather than something that depends on CSS to be reachable at all.
4. **The card was invisible in Outlook.** Light text sat on a background
   supplied by a CSS gradient and a `background-color` on a `<div>`. Word
   honours neither reliably; the failure mode is near-white text on white.

The redesign keeps the aesthetic — same palette, same wordmark, same gyroscope,
same glitch on the name — and inverts every one of those failure modes:

- The disclaimer uses `<details>`/`<summary>`. Clients that support it fold the
  notice away; clients that strip the tags keep the text, so it **degrades to
  fully visible**. That is the correct direction for a legal notice.
- The label inside `<summary>` is wrapped in a `<span>` carrying its own inline
  styles, because stripping a tag takes its `style` attribute with it.
- The card background is set with a `bgcolor` attribute as well as CSS, and
  Outlook gets a flat fill through a conditional block. Contrast holds even
  when every modern feature is gone.
- No comment in the file contains a literal style tag. Sanitizers that strip
  styling by regex will match from a mention in a comment all the way to the
  real closing tag and take the markup in between with it. (This is not
  hypothetical — it ate the card in this repo's own preview build until the
  mention was removed.)

---

## 3. What actually makes it next-gen

Motion was never the differentiator; nearly every client throws it away. These
are the additions that do something a plain signature cannot:

**Scan to save contact.** A QR beside the contact block. A recipient points a
phone at their monitor and the contact card is saved — no typing, no OCR, no
"can you send me your number again". It is a plain `<img>`, so it works in
every client including Word-rendered Outlook.

The payload is the **`.vcf` URL**, not the contact card itself, and that is
forced rather than chosen. A MECARD payload carrying the actual details needs
129 characters, which is a version-8 symbol at 53×53 modules; it does not read
dependably below about 208px. Dropping the website gets that to 132px and
dropping the company name too gets it to 120px — still far too large for a
600px card, and both cost real data. The URL is 33 characters, a version-3
symbol at 33×33 modules, and is dependable from 72px. Displayed at 88px.

`make-contact-assets.py` measures this rather than assuming it. Note that
decoding is **not monotonic in display size** — a symbol can read at 116px,
fail at 120 and 124, then read again at 128, because resampling beats against
the module grid. So the script reports the size above which decoding never
fails again, not the first size that happens to work; the naive version of that
check reported 58px for a code whose real dependable floor is 72px.

**The trade this makes:** the QR is dead until `assets/jeff-keller.vcf` is
uploaded to the URL it encodes. It is a real domain and the file is in this
repo, but the path has to exist before the code does anything. See §5.

**One-tap add to contacts.** The same `.vcf` behind a button, for people
reading on the device they want the contact on.

**Machine-readable identity.** The block is marked up as a schema.org `Person`
with a nested `worksFor` `Organization`. Contact extractors, CRMs and Google's
own parsers read structured markup rather than guessing at a text blob.

**Dark mode that is intentional rather than accidental.** `color-scheme` is
declared, and the palette is restated under Outlook.com's `[data-ogsc]` /
`[data-ogsb]` rewriting hooks. Without this a dark-designed card gets
"helpfully" inverted into pale grey text on white.

**Motion that asks permission.** Every animation sits inside
`@media (prefers-reduced-motion: no-preference)`. The gyroscope rings are CSS
rather than SVG SMIL specifically so that gate can reach them — and so they
come to rest as a static mark where CSS is stripped, instead of vanishing. The
name glitch is bounded to two iterations on hover rather than looping forever;
a permanent fault reads as a fault.

**Accessibility that survives.** Layout tables are `role="presentation"`,
decorative glyphs are `aria-hidden`, the QR has a real alt text, links have a
visible `:focus-visible` ring, and every colour pair clears WCAG AA on the card
background — the original's `#64748b` on `#06080f` was 4.2:1, just under, and
is now `#8695a8` at 6.6:1.

**An animation layer, gated.** A boot sequence assembles the card top-left to
bottom-right over about 0.9s; the job title types itself in behind a caret; a
caret blinks in the header strip; CRT scanlines drift one line-pair every eight
seconds. Opening the confidentiality notice starts a ten-second fuse bar, after
which the panel folds itself away again — hovering the panel pauses the fuse, so
it cannot shut from under someone who is reading it. All of it lives inside `prefers-reduced-motion: no-preference`, which
matters for more than politeness — the boot keyframes are what set the starting
opacity, so a client that drops the styling, or a reader who asked for less
motion, gets a finished card rather than an empty one. Verified: with the style
element stripped, every animated element computes to `opacity: 1`.

**The notice toggle rides the action row.** It sits inline with *Add to
Contacts* and *Send a Text* rather than on a line of its own, which takes 36px
off the closed card — 271px rather than 307px. That needed the panel to be a
*sibling* of `<details>` rather than a child, so the toggle can be inline while
the panel spans the full card. Opening is then a `:has()` away, guarded by
`@supports selector(:has(*))` so that where `:has()` is missing the notice
simply stays visible rather than becoming collapsed and unopenable.

One wrinkle worth knowing: after the fuse folds the panel, `<details>` is still
`open` in the DOM, so the first click on the toggle closes that state with no
visible change and the second reopens it. CSS cannot write DOM state back, so a
one-click reopen is not available without JavaScript, which no mail client will
run. The panel is never unreachable — it just costs an extra click in that one
case.

**A compact reply variant.** The full card belongs on a first contact. Pasting
it into the twelfth message of a thread is what turns a good signature into
noise. `mahout-signature-reply.html` is three lines and no images.

**A print stylesheet.** A signature printed as a black slab is a real cost in
toner. Under `@media print` the card drops to ink on white.

**Size.** 21 KB. Gmail clips a message at 102 KB and hides everything after the
cut behind a "view entire message" link — which is exactly where a signature
lives.

---

## 4. Placeholders to replace before use

| Where | Placeholder | Replace with |
|---|---|---|
| `.vcf` links (×2) | `https://mahoutcomputer.com/jk.vcf` | wherever you host `assets/jeff-keller.vcf` |
| QR `src` | `https://mahoutcomputer.com/sig/qr-url.png` | hosted `assets/qr-url.png` |
| Outlook logo `src` | `https://mahoutcomputer.com/sig/mark-gyro.png` | hosted `assets/mark-gyro.png` |

Also update `VCF_URL` in `build/make-contact-assets.py` and re-run it, or the
QR will keep pointing at the placeholder.

> **Nothing in the signature asserts a security property.** The first draft
> carried `SECURE NETWORK NODE // 256-BIT` and `LATENCY: 0.04ms`; a later
> revision replaced those with `S/MIME SIGNED · DMARC ENFORCED` and a
> placeholder certificate thumbprint. Both were fiction — the second kind
> worse, because it was plausible. For a company selling IT services, a
> security claim a recipient cannot verify is worth less than nothing.
>
> The header strip is now a shell prompt, `jeff@mahout:~$` with a blinking
> caret. It is chrome, and it claims nothing. If you do configure S/MIME or
> DMARC, §8 is where to say so — and by then the mail client will be showing
> its own trust indicator, which counts for far more than a line of text.

---

## 5. Hosting the assets

Images in email cannot be `data:` URIs — Gmail and Outlook both refuse them.
Everything in `assets/` needs a public HTTPS URL. Any static host works; the
files total under 8 KB.

Serve the `.vcf` as `text/vcard` so phones offer to import it instead of
displaying it as text. For nginx:

```nginx
location = /jk.vcf {
    default_type text/vcard;
    add_header Content-Disposition 'attachment; filename="jeff-keller.vcf"';
}
```

Use paths that will not move. A signature lives in other people's archives for
years, and a 404 there is a dead QR in every message you have ever sent.

**No tracking pixel.** There is deliberately no per-recipient image, beacon or
redirect in this signature. A "live status badge" served per open is technically
easy and is the usual next thing people reach for — it is also a read receipt
the recipient never agreed to, on every message, forever. Not worth it.

---

## 6. Installing it

**Gmail / Google Workspace** — open `preview.html` in a browser, select the
first panel's rendered signature, copy, and paste into Settings → Signature.
Gmail keeps the inline styles and discards the style element, which is the
"Gmail" panel in the preview. Pasting the raw HTML source will not work.

**Outlook (Windows, desktop)** — save `mahout-signature.html` into
`%APPDATA%\Microsoft\Signatures\` as `Mahout.htm`, then pick it in
File → Options → Mail → Signatures. Editing it in Outlook's own editor will
rewrite the markup and lose the conditionals, so edit the file directly.

**Outlook on the web / Microsoft 365** — Settings → Mail → Compose and reply.
Same copy-from-browser method as Gmail; the `[data-ogsc]` rules are what keep
the card correct when the reader has dark mode on.

**Apple Mail** — set any placeholder signature first, quit Mail, then replace
the body of the matching `.mailsignature` file in
`~/Library/Mail/V*/MailData/Signatures/`, keeping the header lines at the top.
Apple Mail renders essentially all of this, collapse and motion included.

Set the compact variant as your reply/forward signature wherever the client
supports separate ones.

---

## 7. Where each feature lands

| | Apple Mail / iOS | Outlook.com / M365 web | Gmail web | Outlook Win (Word) |
|---|---|---|---|---|
| Card, colours, contrast | ✅ | ✅ | ✅ | ✅ flat |
| Rounded corners, shadow | ✅ | ✅ | ✅ | ➖ square |
| Gyroscope logo | ✅ SVG | ✅ SVG | ➖ raster | ➖ raster |
| QR + contact block | ✅ | ✅ | ✅ | ✅ |
| Buttons | ✅ | ✅ | ✅ | ✅ VML |
| Disclaimer collapsed | ✅ | ➖ shown in full | ➖ shown in full | ➖ shown in full |
| Hover / motion | ✅ | partial | ➖ | ➖ |
| Column stacking | ✅ | ✅ | ➖ | ➖ |
| schema.org markup | ✅ | ✅ | ✅ | ✅ |

✅ works · ➖ degrades to a defined fallback · nothing here breaks

---

## 8. The layer that is not HTML

The most visible signature upgrade available in 2026 is not in the message body
at all — it is what the inbox shows *before* the message is opened.

- **DMARC at `p=reject`**, on top of aligned SPF and DKIM. Prerequisite for
  everything below, and the single biggest deliverability change most small
  senders can make.
- **BIMI.** With DMARC enforced and a Verified Mark Certificate, Gmail, Apple
  Mail and Yahoo show the Mahout logo beside the sender name in the message
  list, with a verification badge. Every recipient sees it, including the ones
  who never scroll to the signature.
- **S/MIME.** Signs the message itself, and the client then shows its own trust
  indicator — worth considerably more than any line of text in the body claiming
  the message is signed, which is exactly why the signature no longer carries
  one. If you want to state a certificate thumbprint in the disclaimer, do it
  once the certificate exists and the value is real.

None of this is HTML, and all of it outranks anything the signature body can do.

---

## 9. Rebuilding

```bash
pip install segno                       # required
pip install opencv-python-headless      # optional, verifies QR legibility

python3 signature/build/make-contact-assets.py   # vCard + QRs
python3 signature/build/make-preview.py          # preview.html
```

Edit `CONTACT` and `VCF_URL` at the top of `make-contact-assets.py`; everything
else derives from them. After changing anything in the signature, regenerate the
preview and check the Gmail and Outlook panels — those are the two that catch
regressions.
