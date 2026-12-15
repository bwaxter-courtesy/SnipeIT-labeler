<#
.SYNOPSIS
    Add desk phones to Snipe-IT by scanning serial + MAC, then print a Zebra label.
    Pure PowerShell - no Python or modules required.

.DESCRIPTION
    Flow:
      1. One-off or bulk?
      2. Pick a phone model (pulled live from the "Desk Phones" category)
      3. Scan serial  -> becomes the asset Name and Serial
      4. Scan MAC     -> normalized to AA:BB:CC:DD:EE:FF, saved to "MAC Address (LAN 1)"
      5. Asset is created in Snipe-IT with status "Pending"
      6. Label printed on the Zebra GK420d (2" x 1" ZPL label, with the
         per-category label templates described in README.md)

    Bulk mode keeps the chosen model and loops on serial/MAC until you enter Q.
    Reprint mode (R) prints a label for any asset tag, not just phones.

    Config (SNIPE_URL, SNIPE_API_KEY, LABEL_PRINTER_NAME) is read from a .env file
    next to this script (copy .env.example to .env and fill it in).

.PARAMETER DryRun
    Don't create anything in Snipe-IT and don't print. Shows the ZPL that would be
    sent and saves it to last_label.zpl (paste into labelary.com to preview).
#>
[CmdletBinding()]
param(
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------- #
# Settings
# --------------------------------------------------------------------------- #
$PhoneCategoryName = 'Desk Phones'          # models are listed from this category
$StatusName        = 'Pending'              # status new phones are created with
$CompanyName       = 'Courtesy Auto Group'  # label printing requires a company
$MacFieldName      = 'MAC Address (LAN 1)'  # custom field the MAC is written to

$EnvCandidates = @(
    (Join-Path $PSScriptRoot '.env')
)
$LogFile       = Join-Path $PSScriptRoot 'add-phone.log'
$LastLabelFile = Join-Path $PSScriptRoot 'last_label.zpl'

# --- Label layout (see README.md "Label design") ---
$LabelW = 406          # 2" x 1" die-cut at 203 dpi
$LabelH = 203
$QrMag  = 4
$DefaultFields = @('SN: {native:serial:Serial Number}', '', '', '')  # Data Field 1-4 defaults
$NotesDelim = '##### Asset Tag #####'   # wraps the per-category JSON template in category notes
$NullToken  = '{null}'                  # forces a field blank, overriding its default
$TokenRegex = '\{(native|cf):([^:}]+):([^}]*)\}'

# Windows PowerShell 5.1 defaults can omit TLS 1.2.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# --------------------------------------------------------------------------- #
# RAW printing through the Windows spooler (winspool.drv)
# --------------------------------------------------------------------------- #
if (-not ('RawPrinter' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class RawPrinter {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public class DOCINFO {
        [MarshalAs(UnmanagedType.LPWStr)] public string pDocName;
        [MarshalAs(UnmanagedType.LPWStr)] public string pOutputFile;
        [MarshalAs(UnmanagedType.LPWStr)] public string pDataType;
    }

    [DllImport("winspool.drv", EntryPoint = "OpenPrinterW", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool OpenPrinter(string name, out IntPtr hPrinter, IntPtr pDefault);
    [DllImport("winspool.drv", SetLastError = true)]
    static extern bool ClosePrinter(IntPtr hPrinter);
    [DllImport("winspool.drv", EntryPoint = "StartDocPrinterW", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern int StartDocPrinter(IntPtr hPrinter, int level, [In] DOCINFO di);
    [DllImport("winspool.drv", SetLastError = true)]
    static extern bool EndDocPrinter(IntPtr hPrinter);
    [DllImport("winspool.drv", SetLastError = true)]
    static extern bool StartPagePrinter(IntPtr hPrinter);
    [DllImport("winspool.drv", SetLastError = true)]
    static extern bool EndPagePrinter(IntPtr hPrinter);
    [DllImport("winspool.drv", SetLastError = true)]
    static extern bool WritePrinter(IntPtr hPrinter, byte[] buf, int count, out int written);

    public static void Send(string printerName, byte[] data) {
        IntPtr h;
        if (!OpenPrinter(printerName, out h, IntPtr.Zero))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "Cannot open printer '" + printerName + "'");
        try {
            DOCINFO di = new DOCINFO();
            di.pDocName = "Label";
            di.pDataType = "RAW";
            if (StartDocPrinter(h, 1, di) == 0)
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "StartDocPrinter failed");
            try {
                if (!StartPagePrinter(h))
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "StartPagePrinter failed");
                int written;
                if (!WritePrinter(h, data, data.Length, out written) || written != data.Length)
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "WritePrinter failed");
                EndPagePrinter(h);
            } finally {
                EndDocPrinter(h);
            }
        } finally {
            ClosePrinter(h);
        }
    }
}
'@
}

# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0}  {1,-8}  {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -Path $LogFile -Value $line
}

function Write-Ok([string]$m)   { Write-Host "  $m" -ForegroundColor Green }
function Write-Warn([string]$m) { Write-Host "  ! $m" -ForegroundColor Yellow }
function Write-Err([string]$m)  { Write-Host "  ! $m" -ForegroundColor Red }

# Thrown to abandon the current phone and go back to the serial prompt.
function Stop-Phone([string]$Reason) { throw [System.OperationCanceledException]::new($Reason) }

function Read-DotEnv([string]$Path) {
    $cfg = @{}
    foreach ($line in Get-Content $Path) {
        if ($line -match '^\s*#' -or $line -notmatch '=') { continue }
        $k, $v = $line -split '=', 2
        $cfg[$k.Trim()] = $v.Trim().Trim('"', "'")
    }
    return $cfg
}

function Read-YesNo([string]$Prompt) {
    $c = (Read-Host "$Prompt [y/n]").Trim().ToLower()
    return ($c -in 'y', 'yes')
}

function Read-RetryOrSkip {
    while ($true) {
        $c = (Read-Host '    Retry or skip? [r/s]').Trim().ToLower()
        if ($c -in 'r', 'retry') { return $true }
        if ($c -in 's', 'skip')  { return $false }
    }
}

# Calls the Snipe-IT API. Snipe-IT often returns HTTP 200 with
# {"status":"error"} on validation failures / not found, so callers check .status.
function Invoke-Snipe([string]$Method, [string]$Endpoint, $Body = $null) {
    $uri = "$script:ApiBase$Endpoint"
    while ($true) {
        try {
            $params = @{ Method = $Method; Uri = $uri; Headers = $script:Headers; TimeoutSec = 30 }
            if ($null -ne $Body) {
                $params.Body        = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 5))
                $params.ContentType = 'application/json'
            }
            return Invoke-RestMethod @params
        } catch {
            $msg = $_.Exception.Message
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg += ' - ' + $_.ErrorDetails.Message }
            Write-Log "API error $Method ${Endpoint}: $msg" 'ERROR'
            Write-Err "Snipe-IT request failed ($Method $Endpoint): $msg"
            if (-not (Read-RetryOrSkip)) { Stop-Phone 'API request skipped' }
        }
    }
}

function Get-AllRows([string]$Endpoint) {
    $sep = if ($Endpoint.Contains('?')) { '&' } else { '?' }
    return @((Invoke-Snipe GET "$Endpoint${sep}limit=500").rows)
}

# Strip separators, validate 12 hex digits, return AA:BB:CC:DD:EE:FF (or $null).
function Format-Mac([string]$Raw) {
    $hex = ($Raw -replace '[^0-9A-Fa-f]', '').ToUpper()
    if ($hex.Length -ne 12) { return $null }
    return (($hex -split '(..)' | Where-Object { $_ }) -join ':')
}

function Test-LooksLikeMac([string]$s) {
    return ($s -replace '[:\-\.]', '') -match '^[0-9A-Fa-f]{12}$'
}

# --------------------------------------------------------------------------- #
# Startup: config + lookups
# --------------------------------------------------------------------------- #
function Initialize-Session {
    $envFile = $EnvCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $envFile) { throw "No .env found. Looked in:`n  $($EnvCandidates -join "`n  ")" }
    $cfg = Read-DotEnv $envFile
    foreach ($k in 'SNIPE_URL', 'SNIPE_API_KEY', 'LABEL_PRINTER_NAME') {
        if (-not $cfg[$k]) { throw "Missing $k in $envFile" }
    }
    $script:SnipeUrl = $cfg.SNIPE_URL.TrimEnd('/')
    $script:ApiBase  = "$script:SnipeUrl/api/v1"
    $script:Headers  = @{ Authorization = "Bearer $($cfg.SNIPE_API_KEY)"; Accept = 'application/json' }
    $script:Printer  = $cfg.LABEL_PRINTER_NAME

    Write-Host 'Connecting to Snipe-IT...' -ForegroundColor DarkGray

    $cat = Get-AllRows '/categories' | Where-Object { $_.name -eq $PhoneCategoryName } | Select-Object -First 1
    if (-not $cat) { throw "Category '$PhoneCategoryName' not found in Snipe-IT." }
    $script:CategoryId = $cat.id

    $status = Get-AllRows '/statuslabels' | Where-Object { $_.name -eq $StatusName } | Select-Object -First 1
    if (-not $status) { throw "Status label '$StatusName' not found in Snipe-IT." }
    $script:StatusId = $status.id

    $company = Get-AllRows '/companies' | Where-Object { $_.name -eq $CompanyName } | Select-Object -First 1
    if (-not $company) { throw "Company '$CompanyName' not found in Snipe-IT." }
    $script:CompanyId = $company.id

    # Custom fields: needed for the MAC column and for {cf:id:...} label tokens.
    $script:FieldNames = @{}
    foreach ($f in Get-AllRows '/fields') {
        $script:FieldNames[[string]$f.id] = $f.name
        if ($f.name -eq $MacFieldName) { $script:MacColumn = $f.db_column_name }
    }
    if (-not $script:MacColumn) { throw "Custom field '$MacFieldName' not found in Snipe-IT." }

    $script:CompanyPhoneCache = @{}
    $script:CategoryTemplateCache = @{}
}

# --------------------------------------------------------------------------- #
# Label: fetch asset, resolve category template, build ZPL, print
# --------------------------------------------------------------------------- #
function Get-CompanyPhone($CompanyId) {
    $key = [string]$CompanyId
    if (-not $script:CompanyPhoneCache.ContainsKey($key)) {
        $c = Invoke-Snipe GET "/companies/$CompanyId"
        $script:CompanyPhoneCache[$key] = if ($c.status -ne 'error' -and $c.phone) { ([string]$c.phone).Trim() } else { '' }
    }
    return $script:CompanyPhoneCache[$key]
}

# Returns the category's label template (field_1..field_4) or $null.
# Snipe-IT's API HTML-entity-escapes notes (" -> &quot;), so decode before parsing.
function Get-CategoryTemplate($CategoryId) {
    if ($null -eq $CategoryId) { return $null }
    $key = [string]$CategoryId
    if (-not $script:CategoryTemplateCache.ContainsKey($key)) {
        $tpl = $null
        $cat = Invoke-Snipe GET "/categories/$CategoryId"
        $text = [System.Net.WebUtility]::HtmlDecode([string]$cat.notes)
        $start = $text.IndexOf($NotesDelim)
        if ($start -ge 0) {
            $after = $start + $NotesDelim.Length
            $end = $text.IndexOf($NotesDelim, $after)
            if ($end -ge 0) {
                try { $tpl = $text.Substring($after, $end - $after).Trim() | ConvertFrom-Json } catch { $tpl = $null }
            }
        }
        $script:CategoryTemplateCache[$key] = $tpl
    }
    return $script:CategoryTemplateCache[$key]
}

function Resolve-Token([string]$Kind, [string]$Key, $Asset) {
    if ($Kind -eq 'native') {
        $v = switch ($Key) {
            'serial'        { $Asset.serial }
            'asset_tag'     { $Asset.asset_tag }
            'model'         { $Asset.model.name }
            'name'          { $Asset.name }
            'location'      { $Asset.location.name }
            'assigned_to'   { $Asset.assigned_to.name }
            'purchase_date' { $Asset.purchase_date.date }
            default         { '' }
        }
        return [string]$v
    }
    $fieldName = $script:FieldNames[$Key]
    if (-not $fieldName -or -not $Asset.custom_fields) { return '' }
    $cf = $Asset.custom_fields.PSObject.Properties[$fieldName]
    if ($cf) { return [string]$cf.Value.value }
    return ''
}

# Replace every {native:...}/{cf:...} token in $Template with the asset's value.
function Resolve-LabelText([string]$Template, $Asset) {
    $sb = New-Object System.Text.StringBuilder
    $pos = 0
    foreach ($m in [regex]::Matches($Template, $TokenRegex)) {
        [void]$sb.Append($Template.Substring($pos, $m.Index - $pos))
        [void]$sb.Append((Resolve-Token $m.Groups[1].Value $m.Groups[2].Value $Asset))
        $pos = $m.Index + $m.Length
    }
    [void]$sb.Append($Template.Substring($pos))
    return $sb.ToString()
}

function Get-DataFields($Asset) {
    $tpl = Get-CategoryTemplate $Asset.category.id
    $out = @()
    for ($i = 1; $i -le 4; $i++) {
        $value = if ($tpl) { [string]$tpl."field_$i" } else { '' }
        if ($value -and $value.Trim() -eq $NullToken) { $out += '' }
        elseif ($value) { $out += (Resolve-LabelText $value $Asset) }
        else { $out += (Resolve-LabelText $DefaultFields[$i - 1] $Asset) }
    }
    return $out
}

function ConvertTo-ZplSafe($Text) {
    return ([string]$Text).Replace('^', ' ').Replace('~', ' ').Trim()
}

function New-LabelZpl([string]$TagDisplay, [string]$Company, [string]$Phone, [string]$QrUrl, [string[]]$F, [int]$Copies = 1) {
    $e = { param($t) ConvertTo-ZplSafe $t }
    # ^PQ = print quantity; omitted for 1 copy (printer default is 1).
    $qty = if ($Copies -gt 1) { "^PQ$Copies`n" } else { '' }
    return (
        "^XA`n" +
        "^CI28`n" +
        "^PW$LabelW`n" +
        "^LL$LabelH`n" +
        "^FO20,20^BQN,2,$QrMag^FDMA,$QrUrl^FS`n" +
        "^FO20,170 ^FB135,0,1,C^A0N,25,25^FD$(& $e $TagDisplay)^FS`n" +
        "^FO170,30^FB215,2,0,L^A0N,25,25^FD$(& $e $Company)^FS`n" +
        "^FO170,55^FB220,2,0,L^A0N,20,20^FD$(& $e $Phone)^FS`n" +
        "^FO170,78^GB215,0,1^FS`n" +
        "^FO170,90^FB215,1,1,L^A0N,25,25^FD$(& $e $F[0])^FS`n" +
        "^FO170,117^FB215,1,2,L^A0N,25,25^FD$(& $e $F[1])^FS`n" +
        "^FO170,144^FB215,1,1,L^A0N,25,25^FD$(& $e $F[2])^FS`n" +
        "^FO170,171^FB215,1,1,L^A0N,25,25^FD$(& $e $F[3])^FS`n" +
        $qty +
        "^XZ`n"
    )
}

function Test-PrinterOffline {
    try {
        $p = Get-CimInstance Win32_Printer -Filter ("Name='{0}'" -f $script:Printer.Replace("'", "''"))
    } catch { return $false }
    if (-not $p) { throw "Printer '$($script:Printer)' is not installed on this PC." }
    return ($p.WorkOffline -or $p.PrinterStatus -eq 7)
}

function Send-Zpl([string]$Zpl) {
    if (Test-PrinterOffline) {
        if (-not (Read-YesNo "  ! Printer '$($script:Printer)' is offline. Send to queue anyway?")) {
            throw 'Printer offline - print skipped.'
        }
    }
    [RawPrinter]::Send($script:Printer, [Text.Encoding]::UTF8.GetBytes($Zpl))
}

# Fetches the asset by tag and prints its label. Returns $true on success.
function Invoke-PrintLabel([string]$Tag, [int]$Copies = 1) {
    try {
        $asset = Invoke-Snipe GET "/hardware/bytag/$([uri]::EscapeDataString($Tag))"
        if ($asset.status -eq 'error') { throw "No asset with tag '$Tag' in Snipe-IT." }
        if (-not $asset.company -or -not $asset.company.id) { throw "Asset $Tag has no company assigned." }

        $companyName = ([string]$asset.company.name).Trim()
        $phone = Get-CompanyPhone $asset.company.id
        if (-not $phone) { Write-Warn "Company '$companyName' has no phone number - printing without one." }

        $fields = Get-DataFields $asset
        $tagText = [string]$asset.asset_tag
        if ($tagText -match '^\d+$') { $tagText = $tagText.PadLeft(5, '0') }
        $tagDisplay = "Asset #$tagText"
        $qrUrl = "$script:SnipeUrl/hardware/bytag/$($asset.asset_tag)"

        $zpl = New-LabelZpl $tagDisplay $companyName $phone $qrUrl $fields $Copies
        [IO.File]::WriteAllText($LastLabelFile, $zpl)
        $copyText = if ($Copies -gt 1) { " (x$Copies)" } else { '' }

        if ($DryRun) {
            Write-Host "`n$zpl" -ForegroundColor DarkGray
            Write-Ok "DRY RUN - label ZPL saved to $LastLabelFile (not printed)$copyText."
        } else {
            Send-Zpl $zpl
            Write-Ok "Label sent to '$($script:Printer)'${copyText}: $tagDisplay | $($fields[0])"
            Write-Log "Label printed${copyText}: $tagDisplay | $($fields[0]) | $companyName"
        }
        return $true
    } catch {
        Write-Err "Label not printed: $($_.Exception.Message)"
        Write-Log "Label print failed for ${Tag}: $($_.Exception.Message)" 'ERROR'
        return $false
    }
}

# --------------------------------------------------------------------------- #
# Menus
# --------------------------------------------------------------------------- #
function Select-Mode {
    while ($true) {
        Write-Host ''
        Write-Host '=== Add Phones to Snipe-IT ===' -ForegroundColor Cyan
        if ($DryRun) { Write-Host 'DRY RUN - nothing will be created or printed.' -ForegroundColor Magenta }
        Write-Host '  1) One-off (single phone)'
        Write-Host '  2) Bulk    (many phones, same model)'
        Write-Host '  R) Reprint a label by asset tag'
        Write-Host '  Q) Quit'
        switch ((Read-Host 'Choose').Trim().ToUpper()) {
            '1' { return 'one' }
            '2' { return 'bulk' }
            'R' { return 'reprint' }
            'Q' { return 'quit' }
        }
    }
}

function Read-Copies {
    while ($true) {
        $c = (Read-Host 'How many label copies? [Enter = 1]').Trim()
        if (-not $c) { return 1 }
        $n = 0
        if ([int]::TryParse($c, [ref]$n) -and $n -ge 1 -and $n -le 99) { return $n }
        Write-Warn 'Enter a number from 1 to 99, or just press Enter for 1.'
    }
}

function Select-Model {
    $models = @(Get-AllRows "/models?category_id=$script:CategoryId&sort=name&order=asc")
    if ($models.Count -eq 0) { throw "No models found in category '$PhoneCategoryName'." }
    while ($true) {
        Write-Host ''
        Write-Host 'Phone models:' -ForegroundColor Cyan
        for ($i = 0; $i -lt $models.Count; $i++) {
            Write-Host ('  {0,2}) {1} {2}' -f ($i + 1), $models[$i].manufacturer.name, $models[$i].name)
        }
        Write-Host '   B) Back'
        $c = (Read-Host 'Select model').Trim()
        if ($c.ToUpper() -eq 'B') { return $null }
        $n = 0
        if ([int]::TryParse($c, [ref]$n) -and $n -ge 1 -and $n -le $models.Count) { return $models[$n - 1] }
        Write-Warn 'Invalid choice.'
    }
}

# --------------------------------------------------------------------------- #
# Per-phone workflow
# --------------------------------------------------------------------------- #

# Returns a serial string, or $null if the operator wants to stop.
function Read-Serial {
    while ($true) {
        $s = (Read-Host "`nScan SERIAL number (Q to finish)").Trim().ToUpper()
        if (-not $s) { continue }
        if ($s -eq 'Q') { return $null }
        if ((Test-LooksLikeMac $s) -and -not (Read-YesNo "  '$s' looks like a MAC address. Use it as the serial anyway?")) { continue }
        return $s
    }
}

function Read-Mac {
    while ($true) {
        $raw = (Read-Host 'Scan MAC address').Trim()
        if (-not $raw) { continue }
        $mac = Format-Mac $raw
        if ($mac) { return $mac }
        Write-Warn "'$raw' isn't a valid MAC (need 12 hex digits). Try again."
    }
}

function Find-AssetBySerial([string]$Serial) {
    $resp = Invoke-Snipe GET "/hardware/byserial/$([uri]::EscapeDataString($Serial))"
    if ($resp.status -eq 'error') { return $null }
    if ($resp.total -gt 0 -and $resp.rows) { return $resp.rows[0] }
    return $null
}

# Fallback only if Snipe-IT's own auto-increment isn't handing out tags:
# highest numeric tag across all assets (incl. archived/deleted) + 1, 5-digit padded.
function Get-NextAssetTag {
    $max = 0
    foreach ($q in '', '&status=Archived', '&status=Deleted') {
        $offset = 0
        do {
            $resp = Invoke-Snipe GET "/hardware?limit=500&offset=$offset$q"
            foreach ($r in @($resp.rows)) {
                $n = 0
                if ([int]::TryParse([string]$r.asset_tag, [ref]$n) -and $n -gt $max) { $max = $n }
            }
            $offset += 500
        } while ($offset -lt [int]$resp.total)
    }
    return ($max + 1).ToString('00000')
}

function New-PhoneAsset($Model, [string]$Serial, [string]$Mac) {
    $body = [ordered]@{
        name       = $Serial
        serial     = $Serial
        model_id   = $Model.id
        status_id  = $script:StatusId
        company_id = $script:CompanyId
    }
    $body[$script:MacColumn] = $Mac

    $resp = Invoke-Snipe POST '/hardware' $body
    if ($resp.status -ne 'success') {
        $msgs = $resp.messages | ConvertTo-Json -Compress -Depth 5
        # Auto-increment off? Snipe-IT will complain about asset_tag - assign one ourselves.
        if ($msgs -match 'asset_tag') {
            $body['asset_tag'] = Get-NextAssetTag
            Write-Warn "Snipe-IT didn't auto-assign a tag; using $($body['asset_tag'])."
            $resp = Invoke-Snipe POST '/hardware' $body
        }
    }
    if ($resp.status -ne 'success') {
        $msgs = $resp.messages | ConvertTo-Json -Compress -Depth 5
        Write-Log "Create failed for $Serial : $msgs" 'ERROR'
        Stop-Phone "Snipe-IT refused to create the asset: $msgs"
    }
    return $resp.payload
}

# Returns $false when the operator chose to stop (Q at the serial prompt).
function Add-OnePhone($Model, [int]$Copies = 1) {
    $serial = Read-Serial
    if ($null -eq $serial) { return $false }

    try {
        $existing = Find-AssetBySerial $serial
        if ($existing) {
            Write-Warn ("Serial $serial already exists as asset {0} ({1}, {2})." -f `
                $existing.asset_tag, $existing.model.name, $existing.status_label.name)
            if (Read-YesNo '  Reprint its label?') { [void](Invoke-PrintLabel $existing.asset_tag $Copies) }
            return $true
        }

        $mac = Read-Mac
        Write-Host ('  {0} {1} | Serial: {2} | MAC: {3}' -f $Model.manufacturer.name, $Model.name, $serial, $mac)

        if ($DryRun) {
            Write-Ok 'DRY RUN - would create this asset as Pending and print its label.'
            return $true
        }

        $asset = New-PhoneAsset $Model $serial $mac
        $tag = [string]$asset.asset_tag
        Write-Log "Created asset $tag | $($Model.name) | SN $serial | MAC $mac"
        Write-Ok "Created asset $tag ($StatusName)"
        [void](Invoke-PrintLabel $tag $Copies)
    } catch [System.OperationCanceledException] {
        Write-Err "Skipped: $($_.Exception.Message)"
    }
    return $true
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #
try {
    Initialize-Session
    Write-Log '=== Session started ==='

    while ($true) {
        $mode = Select-Mode
        if ($mode -eq 'quit') { break }

        $copies = Read-Copies

        if ($mode -eq 'reprint') {
            $t = (Read-Host 'Asset tag').Trim()
            if ($t) {
                if ($t -match '^\d+$') { $t = $t.PadLeft(5, '0') }
                try { [void](Invoke-PrintLabel $t $copies) } catch [System.OperationCanceledException] { }
            }
            continue
        }

        $model = Select-Model
        if (-not $model) { continue }
        Write-Host ("`nModel: {0} {1}" -f $model.manufacturer.name, $model.name) -ForegroundColor Cyan

        if ($mode -eq 'one') {
            [void](Add-OnePhone $model $copies)
        } else {
            Write-Host "Bulk mode - $copies label(s) per phone. Scan phones one after another; enter Q at the serial prompt when done." -ForegroundColor Cyan
            while (Add-OnePhone $model $copies) { }
            Write-Host "`nBulk session finished." -ForegroundColor Cyan
        }
    }
    Write-Log '=== Session ended ==='
    Write-Host 'Goodbye.'
} catch {
    Write-Log "Fatal: $($_.Exception.Message)" 'ERROR'
    Write-Err $_.Exception.Message
    Read-Host 'Press Enter to exit'
    exit 1
}
