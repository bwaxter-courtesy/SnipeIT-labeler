# SnipeIT-labeler

A pure PowerShell tool that adds devices to Snipe-IT and prints 2" x 1" asset labels
on a Zebra GK420d. Nothing to install: it runs on Windows PowerShell 5.1 or
PowerShell 7 and uses only Windows' own print spooler.

> **Status:** we are moving off Snipe-IT, so this is kept mainly as a reference for
> the label design and the lessons learned. The label layout, template format and
> printing method carry over to any asset system that has an API.

## Files

| File | What it is |
|---|---|
| `Add-Phone.ps1` | The tool. Adds desk phones and prints labels (and reprints labels for any asset). |
| `Add-Phone.cmd` | Double-click launcher. Runs the script with execution policy bypassed for that run only. |
| `.env.example` | Config template. Copy to `.env` and fill in. `.env` is gitignored. Never commit it. |

## Setup

1. Install the Zebra as a normal Windows printer (driver `ZDesigner GK420d`).
2. Copy `.env.example` to `.env` next to the script and fill in:
   - `SNIPE_URL`: your Snipe-IT base URL, no trailing slash
   - `SNIPE_API_KEY`: a Snipe-IT API token (Account > Manage API Keys)
   - `LABEL_PRINTER_NAME`: the Windows printer name exactly as it appears in Settings
3. Check the settings at the top of `Add-Phone.ps1`. They are looked up by name at
   startup, so the script fails fast if one doesn't exist:
   - `$PhoneCategoryName`: category whose models are offered (`Desk Phones`)
   - `$StatusName`: status for new assets (`Pending`)
   - `$CompanyName`: company assigned to new assets (the label needs one)
   - `$MacFieldName`: custom field that receives the MAC (`MAC Address (LAN 1)`)

## Using it

Run `Add-Phone.cmd`, or `.\Add-Phone.ps1` (add `-DryRun` to create and print nothing).

1. **Mode:** `1` one-off, `2` bulk, `R` reprint a label by asset tag (works for
   any asset, not just phones), `Q` quit.
2. **Copies:** press Enter for 1, or type 1 to 99. In bulk mode this applies to every phone.
3. **Model:** pick from the models in the phone category (pulled live).
4. **Serial:** scan it. It becomes both the asset name and the serial.
   - If the serial already exists, the script offers to reprint that asset's label instead.
   - If it looks like a MAC address, you're asked to confirm (catches wrong-barcode scans;
     Polycom serials legitimately look like MACs).
5. **MAC:** scan it. Any format is accepted (`805e0c25716a`, `80-5E-...`, `805E.0C25...`)
   and it's stored as `80:5E:0C:25:71:6A`. Anything that isn't 12 hex digits is rejected.
6. The asset is created, then its label prints. Bulk mode loops back to the serial
   prompt; enter `Q` there to finish.

Activity is logged to `add-phone.log`. The last label's ZPL is saved to `last_label.zpl`
(both gitignored).

## Label design

Stock: 2" x 1" die-cut, direct thermal, 203 dpi = **406 x 203 dots**.

```
+----------------------------------------------+
| [QR code ]   Company Name                    |
| [ 132x132]   (555) 555-1234                  |
| [  dots  ]   ------------------------------  |
| [        ]   Data Field 1  (default SN: ...) |
| [        ]   Data Field 2                    |
|              Data Field 3                    |
| Asset #00546 Data Field 4                    |
+----------------------------------------------+
```

- **Left:** QR code, with `Asset #<tag>` under it (numeric tags zero-padded to 5 digits).
- **Right:** company name, company phone, a thin rule, then four Data Field lines.
- **QR target:** `<SNIPE_URL>/hardware/bytag/<asset_tag>`. It's keyed on the asset *tag*,
  not the database ID, on purpose: if the asset system changes, a redirect keyed by tag
  keeps every printed QR code working.
- No printed border (the die-cut edge does that) and no "Property of" line.

The exact ZPL (hand-tuned on labelary.com, verified on the physical printer):

```zpl
^XA
^CI28
^PW406
^LL203
^FO20,20^BQN,2,4^FDMA,https://assets.example.com/hardware/bytag/00546^FS
^FO20,170 ^FB135,0,1,C^A0N,25,25^FDAsset #00546^FS
^FO170,30^FB215,2,0,L^A0N,25,25^FDCompany Name^FS
^FO170,55^FB220,2,0,L^A0N,20,20^FD(555) 555-1234^FS
^FO170,78^GB215,0,1^FS
^FO170,90^FB215,1,1,L^A0N,25,25^FDData Field 1^FS
^FO170,117^FB215,1,2,L^A0N,25,25^FDData Field 2^FS
^FO170,144^FB215,1,1,L^A0N,25,25^FDData Field 3^FS
^FO170,171^FB215,1,1,L^A0N,25,25^FDData Field 4^FS
^XZ
```

Notes:
- `^CI28` = UTF-8. `^BQN,2,4` = QR model 2, magnification 4 (a bytag URL is a 33-module
  symbol, so 132 dots square).
- For multiple copies, add `^PQ<n>` before `^XZ`. The printer then prints them as one job.
- Field text is sanitized by replacing `^` and `~` (ZPL control characters) with spaces.
- Use `^LL203`, not `^LL0`. labelary.com renders `^LL0` fine, but it was never tested on the GK420d.
- **Previewing:** run with `-DryRun`, then paste `last_label.zpl` into
  <https://labelary.com/viewer.html> (8 dpmm, 2 x 1 in). Its rendering matched the physical
  prints exactly, which made it the way to iterate on layout without wasting labels.
- Several labels can go in one print job: each `^XA ... ^XZ` block is one label.

## Per-category label templates

Each category can choose what goes in Data Fields 1 to 4. The template is stored as JSON
in the category's **Notes** field, between two delimiter lines, so the rest of the notes
stay free text:

```
Any normal notes text...
##### Asset Tag #####
{
  "field_1": "To Sign In/Out:",
  "field_2": "Dial *43",
  "field_3": "",
  "field_4": "{native:serial:Serial Number}",
  "additional_tags": []
}
##### Asset Tag #####
```

Rules for each field:
- **Blank or missing:** use the default. Field 1 defaults to `SN: {native:serial:Serial Number}`;
  fields 2 to 4 default to blank. A category with no template block gets all the defaults.
- **`{null}`:** force the field blank, overriding a non-blank default.
- **Anything else:** that text, with tokens filled in.

Tokens (the display name after the second colon is for readability only):
- `{native:<key>:<Name>}`: built-in asset attribute. The keys are `serial`, `asset_tag`, `model`, `name`,
  `location`, `assigned_to`, `purchase_date`.
- `{cf:<id>:<Name>}`: custom field, by its numeric ID. Resolved through the current field
  name, so renaming a field doesn't break templates.

Defaults live in code (`$DefaultFields`), not in the stored JSON. Changing a default then
applies to every category that hasn't overridden it. `additional_tags` was reserved for a
second label per asset (e.g. vendor info) and was never built.

## How printing works

The GK420d is a normal named Windows printer, but the script bypasses the driver. It
sends raw ZPL bytes through the spooler (`winspool.drv` `OpenPrinter` /
`StartDocPrinter` with datatype `RAW` / `WritePrinter`), via a small C# class compiled at
runtime with `Add-Type`. Before sending, it checks `Win32_Printer` for `WorkOffline` /
status 7 and asks before queueing to an offline printer. A missing or offline printer never
loses the asset: it's already created, and you can reprint with `R`.

## Snipe-IT API notes

- Auth header: `Authorization: Bearer <token>`. Base path `/api/v1`.
- Endpoints used: `GET /categories`, `/statuslabels`, `/companies`, `/companies/{id}`,
  `/fields`, `/models?category_id=`, `/hardware/byserial/{serial}`, `/hardware/bytag/{tag}`,
  `/categories/{id}`; `POST /hardware`.
- **Errors often come back as HTTP 200** with `{"status":"error", "messages": ...}`, so
  always check `status`. "Not found" from `byserial` / `bytag` looks like that too.
- **Custom fields are set by DB column name** in the POST body (e.g.
  `_snipeit_mac_address_lan_1_5`). Look it up from `GET /fields` (`db_column_name`) rather
  than hard-coding it.
- **`notes` is HTML-entity-escaped by the API** (`"` comes back as `&quot;`). Decode it before
  parsing JSON out of it. This bug once made every category fall back to defaults.
- The created asset comes back under `payload`. Asset tags come from Snipe-IT's
  auto-increment. If that is off, the script falls back to the highest numeric tag + 1
  (5-digit padded, including archived and deleted assets).
- A MAC-format custom field accepts `AA:BB:CC:DD:EE:FF`.

## Removed pieces (in case they're wanted again)

These existed before and were dropped to keep the repo PowerShell-only. They're described
here so they can be rebuilt.

- **`print_label.py`:** the original Python label printer: a loop that took an asset tag and
  printed its label (same layout and templates as above), with `--dry-run` and `--reprint
  <file.zpl>` (send a hand-edited ZPL file straight to the printer). `Add-Phone.ps1`'s
  label code is a direct port of it; reprint-by-tag is mode `R`.
- **Category template editor (Cloudflare Worker):** a Worker on the route
  `/categories/*/edit` injected a script into Snipe-IT's category edit page. The script added
  an "Asset Tag" box under Notes and a Bootstrap modal with four "Label Field" inputs. Typing
  `{` opened an autocomplete of native attributes and custom fields (from `/api/v1/fields`).
  It saved by re-posting the page's own form (session cookie + CSRF token, so no API key in
  the Worker), with the JSON block placed in the notes. Lessons:
  - Hide the block from the visible textarea, but put it back before *any* form submit.
  - Strip any existing block before writing, so repeated submits don't stack blocks.
  - Saving with all fields blank must remove the block (that's how "Reset to Defaults" works).
  - The inlined script lived inside a JS template literal, so a single backtick anywhere
    in it broke the Worker.
  - A tighter Content-Security-Policy in a future Snipe-IT release could block the
    injected script.
  - Without it, templates can still be edited by hand in the category's Notes field.
- **Recycle check-in script:** scanned a retiring computer's serial, checked the asset
  in, set status "Drive Pulled" (creating the asset if missing), appended it to a NinjaRMM
  purge CSV, and printed a 3-line "Ready for Recycle" label.

## Ideas that were never built

- A "print label" button inside the asset system that sends to the local Zebra through a
  small localhost bridge, instead of running a script.
- Template tokens for the model's manufacturer and model number (only the model name exists).
- A second label per asset (`additional_tags`).
- Sending ZPL straight to a networked printer; Brother PT-E500 support.
