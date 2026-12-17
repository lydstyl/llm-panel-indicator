<#
    llm-tray.ps1 — indicateur « LLM locaux » sous Windows.

    Deux affichages, même sémantique de couleurs :
      1. ICÔNE DE ZONE DE NOTIFICATION — 4 pastilles carrées portant les lettres G / M / L / S,
         disposées en grille 2x2 (carré : Windows réduit l'icône à 16x16 en conservant le ratio,
         donc une image large gaspille la place et rend les pastilles minuscules).
      2. HUD — petite fenêtre sans bordure, toujours au premier plan, 4 grosses lettres colorées
         (30 px par défaut, soit ~4x la taille des pastilles d'origine) avec, sous chaque lettre
         des machines en ligne, le compteur de slots « actifs/total » (ex. « 2/3 ») ;
         déplaçable à la souris : elle mémorise sa position dans %USERPROFILE%\llm-tray\hud-pos.json.
         Désactivable avec -NoHud.

        vert    aucune tâche en cours
        orange  une partie des slots tourne, au moins un slot libre (ex. Marie 1/2)
        rouge   tous les slots tournent (saturé)
        gris    serveur arrêté ou PC hors ligne

    Survol de l'icône = état par machine · clic gauche = dashboard · clic droit = menu détaillé.
    Windows 11 n'autorise plus les greffons dans la barre des tâches (API DeskBand morte) : l'icône
    de zone de notification doit être épinglée pour rester visible en permanence.

    Zéro dépendance : Windows PowerShell 5.1 + .NET Framework (System.Windows.Forms / System.Drawing).
    Lancement au logon : windows/llm-tray.vbs (voir install-windows.ps1).

    ⚠️ ENCODAGE : ce fichier doit rester enregistré en UTF-8 **AVEC BOM**. PowerShell 5.1 (le shell
    standard de Windows 11) lit un .ps1 sans BOM comme de l'ANSI/CP1252 : « · » sort alors « Â· » et
    tous les accents sont cassés. Ne jamais réenregistrer ce fichier sans BOM ; en cas de doute,
    install-windows.ps1 réapplique le BOM après téléchargement.

    ⚠️ Syntaxe Windows PowerShell 5.1 : pas d'assignation depuis un `if` (`$x = if (...) {...}`
    est du PowerShell 7 et casse en 5.1) — d'où les if/else explicites ci-dessous.
#>
[CmdletBinding()]
param(
    [int]$IntervalSec = 5,
    [string]$DashboardUrl = 'http://dashboard.lan/',
    [string]$QueueUrl = 'http://prompts.gab.lan/',
    [string]$DashboardFallback = 'http://192.168.3.102',
    [string]$DashboardHostHeader = 'dashboard.lan',
    [string]$QueueFallback = 'http://192.168.3.102:8108',
    [switch]$NoHud,
    [int]$HudChip = 30,
    [switch]$SelfTest      # interne : verifie le bandeau et le menu sans souris, puis quitte
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class LlmTrayIconTools {
    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern bool DestroyIcon(IntPtr handle);
}
"@

# ---------------------------------------------------------------- configuration
# Cibles du dashboard : nom d'hôte d'abord, puis IP + en-tête Host explicite
# (nginx sert un vhost par nom : une requête sur l'IP sans Host renvoie 404).
$Script:DashTargets = @(
    @{ Base = 'http://dashboard.lan'; Host = $null },
    @{ Base = $DashboardFallback;     Host = $DashboardHostHeader }
)
$Script:QueueTargets = @(
    @{ Base = 'http://prompts.gab.lan'; Host = $null },
    @{ Base = $QueueFallback;           Host = $null }
)
$Script:Working = @{}          # dernière cible qui a répondu, par type d'appel
$Script:DefaultPort = 8080

# Taille de l'image d'icône livrée à Windows. Windows la réduit à SM_CXSMICON (16 px en 100 %),
# mais fournir 32 px garde le rendu net aux échelles 150-200 %.
$Script:IconPx = 32
$Script:HudPath = Join-Path $PSScriptRoot 'hud-pos.json'

$Script:Nodes = @(
    [pscustomobject]@{ Id = '224';   Letter = 'G'; Label = 'Gabriel .224'; Ip = '192.168.3.224'; Card = $null },
    [pscustomobject]@{ Id = 'marie'; Letter = 'M'; Label = 'Marie .57';    Ip = '192.168.3.57';  Card = 'marie' },
    [pscustomobject]@{ Id = 'louis'; Letter = 'L'; Label = 'Louis .206';   Ip = '192.168.3.206'; Card = 'louis' },
    [pscustomobject]@{ Id = 'skillorp'; Letter = 'S'; Label = 'SkillORP .249'; Ip = '192.168.3.249'; Card = 'boncoin' }
)

$Script:LevelColor = @{
    'free'    = '#22C55E'
    'partial' = '#F59E0B'
    'busy'    = '#EF4444'
    'off'     = '#6B7280'
}
$Script:LevelText = @{
    'free'    = 'libre'
    'partial' = 'partiel'
    'busy'    = 'saturé'
    'off'     = 'arrêté ou hors ligne'
}

# id interne -> id du nœud dans GET /api/llm-occupancy du dashboard.
# ⚠️ SkillORP s'y appelle « boncoin » (ancien nom de carte) : sans ce mapping, S retombait sur
# la carte /api/pc-boncoin, qui garde un dernier relevé « active » des heures après l'extinction
# du PC (backend SSH mort) → pastille verte alors que la machine est éteinte (constaté 07/12/2026).
$Script:OccIds = @{ '224' = 'gabriel'; 'marie' = 'marie'; 'louis' = 'louis'; 'skillorp' = 'boncoin' }

# ---------------------------------------------------------------- journal
# Un probe qui lève une exception (parse, DNS, timeout) tuait la boucle SANS AUCUNE TRACE :
# l'icône restait figée et rien ne le signalait. Une ligne par cycle dans
# %LOCALAPPDATA%\llm-tray\tray.log, rotation simple au-delà de 200 Ko.
$Script:LogDir = Join-Path $env:LOCALAPPDATA 'llm-tray'
$Script:LogFile = Join-Path $Script:LogDir 'tray.log'
$Script:LogMaxBytes = 200KB

function Write-TrayLog {
    param([string]$Message)
    try {
        if (-not (Test-Path $Script:LogDir)) { New-Item -ItemType Directory -Path $Script:LogDir -Force | Out-Null }
        if (Test-Path $Script:LogFile) {
            if ((Get-Item $Script:LogFile).Length -gt $Script:LogMaxBytes) {
                $keep = Get-Content -Path $Script:LogFile -Tail 400
                Set-Content -Path $Script:LogFile -Value $keep -Encoding UTF8
            }
        }
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -Path $Script:LogFile -Value $line -Encoding UTF8
    } catch { }   # le journal ne doit JAMAIS casser l'indicateur
}

# ---------------------------------------------------------------- instance unique
# Relance manuelle + tache planifiee + dossier Demarrage peuvent se cumuler : deux instances
# donnent deux icones et deux bandeaux. La seconde sort immediatement (sauf -SelfTest).
if (-not $SelfTest) {
    $other = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine -like '*llm-tray.ps1*' }
    if ($other) {
        $ids = @($other | ForEach-Object { $_.ProcessId })
        Write-TrayLog ('deja lance pid ' + ($ids -join ','))
        exit
    }
}

# ---------------------------------------------------------------- accès HTTP
function Get-JsonBody {
    param([string]$Url, [string]$HostHeader, [int]$TimeoutSec = 3)

    if ($HostHeader) {
        # ⚠️ l'en-tête Host ne peut pas passer par -Headers (interdit par .NET) : on le pose sur
        # la propriété Host de la requête, sinon « The 'Host' header must be modified... ».
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Host = $HostHeader
        $req.Timeout = $TimeoutSec * 1000
        $req.UserAgent = 'llm-tray'
        $resp = $null
        $reader = $null
        try {
            $resp = $req.GetResponse()
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
            return $reader.ReadToEnd()
        } finally {
            if ($reader) { $reader.Dispose() }
            if ($resp) { $resp.Dispose() }
        }
    }

    $obj = Invoke-RestMethod -Uri $Url -TimeoutSec $TimeoutSec -UserAgent 'llm-tray'
    return ($obj | ConvertTo-Json -Depth 8 -Compress)
}

function Get-Json {
    param([string]$Path, [string]$Kind = 'dash')

    $targets = $Script:QueueTargets
    if ($Kind -eq 'dash') { $targets = $Script:DashTargets }

    # commencer par la cible qui marchait au cycle précédent
    $ordered = @()
    if ($Script:Working.ContainsKey($Kind)) {
        $last = $Script:Working[$Kind]
        $ordered += $last
        foreach ($t in $targets) { if ($t -ne $last) { $ordered += $t } }
    } else {
        $ordered = $targets
    }

    foreach ($t in $ordered) {
        try {
            $body = Get-JsonBody -Url ($t.Base + $Path) -HostHeader $t.Host
            if (-not $body) { continue }
            $data = $body | ConvertFrom-Json
            $Script:Working[$Kind] = $t
            return $data
        } catch {
            continue
        }
    }
    return $null
}

# Commande du serveur LLM d'une carte : `llm_cmd` peut valoir « — » (collecteur qui ne le
# remplit pas, ex. carte Marie en NInfer) → repli sur `llm_process_cmd` (commande réelle).
function Get-CardCmdText {
    param($Card)
    if ($Card -and $Card.llm_cmd -and ([string]$Card.llm_cmd -ne '—')) { return [string]$Card.llm_cmd }
    if ($Card -and $Card.PSObject.Properties.Name -contains 'llm_process_cmd' -and $Card.llm_process_cmd) {
        return [string]$Card.llm_process_cmd
    }
    return ''
}

# ---------------------------------------------------------------- sondage d'une machine
# Une carte dashboard « figée » (_stale : son backend SSH ne répond plus et sert un dernier
# relevé d'il y a des heures) ne doit JAMAIS décrire un PC éteint en « libre » : le PC de
# SkillORP éteint gardait llm_status=active + 1 slot → pastille S verte (constaté 07/12/2026).
# Seule une carte fraîche, ou le sondage /slots en direct, peut déclarer une machine en ligne.
function Test-CardTrustworthy {
    param($Card)
    if (-not $Card) { return $false }
    if ($Card.PSObject.Properties.Name -contains 'error' -and $Card.error) { return $false }
    if ($Card._stale -eq $true) { return $false }
    return $true
}

function Get-NodeState {
    param([pscustomobject]$Node, $OccNode = $null)

    $state = [pscustomobject]@{
        Id     = $Node.Id
        Letter = $Node.Letter
        Label  = $Node.Label
        Ip     = $Node.Ip
        Level  = 'off'
        Model  = ''
        Active = 0
        Slots  = 0
        Queued = 0
        CtxPct = $null
    }

    # 1) Contrat unique : le dashboard a déjà agrégé /slots ET /status EN PARALLÈLE.
    #    « busy » y est l'union des deux : une machine à 1 slot dont Strata annonce busy est
    #    saturée même si son slot n'est pas encore marqué en traitement.
    if ($OccNode) {
        $state.Model = [string]$OccNode.model
        $state.Active = [int]$OccNode.active
        $state.Slots = [int]$OccNode.slots
        $state.Queued = [int]$OccNode.queued
        if ($null -ne $OccNode.ctx_pct) { $state.CtxPct = [double]$OccNode.ctx_pct }
        if ([string]$OccNode.state -eq 'online') {
            if ($state.Slots -lt 1) { $state.Slots = 1 }
            if ($OccNode.busy) {
                if ($state.Active -ge $state.Slots -or $OccNode.busy_status) { $state.Level = 'busy' }
                else { $state.Level = 'partial' }
            } else {
                $state.Level = 'free'
            }
        }
        return $state
    }

    # 2) Repli (endpoint injoignable) : sondage direct, comportement historique.
    $card = $null
    if ($Node.Card) { $card = Get-Json -Path ('/api/pc-' + $Node.Card) }
    $cardOk = Test-CardTrustworthy $card
    if (-not $cardOk -and $card -and $card._stale -eq $true) {
        Write-TrayLog ('carte figée ignorée : ' + $Node.Id + ' (dernier relevé il y a ' + $card._age_s + ' s)')
    }

    $port = $null
    if ($Node.Id -eq '224') {
        # .224 = dual-boot : Strata sous Windows, llama.cpp sous Pop OS (jamais les deux).
        $info = Get-Json -Path '/api/llm-224'
        if ($info -and $info.state -eq 'running') {
            $state.Model = [string]$info.model
            if ($info.port) { $port = [int]$info.port }
        } elseif ($cardOk -and $card.llm_status -eq 'active') {
            $state.Model = [string]$card.llm_model
            $cmdText = Get-CardCmdText $card
            if ($cmdText -match '--(?:listen-)?port\s+(\d+)') { $port = [int]$Matches[1] }
        } elseif ($cardOk) {
            return $state        # serveur arrêté, machine joignable
        }
    } elseif ($cardOk) {
        if ($card.llm_status -ne 'active') { return $state }
        $state.Model = [string]$card.llm_model
        $cmdText = Get-CardCmdText $card
        if ($cmdText -match '--(?:listen-)?port\s+(\d+)') { $port = [int]$Matches[1] }
        if ($card.PSObject.Properties.Name -contains 'llm_slots_total') {
            $total = 0
            if ([int]::TryParse([string]$card.llm_slots_total, [ref]$total) -and $total -gt 0) {
                $state.Slots = $total      # repli si /slots est injoignable
            }
        }
    }

    # /slots décide de l'état : le tableau donne le nombre RÉEL de slots et l'occupation.
    $ports = @()
    if ($port) { $ports += $port }
    if ($ports -notcontains $Script:DefaultPort) { $ports += $Script:DefaultPort }

    foreach ($p in $ports) {
        $slots = $null
        try {
            $slots = Invoke-RestMethod -Uri ("http://{0}:{1}/slots" -f $Node.Ip, $p) -TimeoutSec 3 -UserAgent 'llm-tray'
        } catch {
            continue
        }
        if (-not $slots) { continue }

        $arr = @($slots)
        if ($arr.Count -eq 0) { continue }

        $state.Slots = $arr.Count
        $busy = 0
        foreach ($s in $arr) {
            if ($s.PSObject.Properties.Name -contains 'is_processing' -and $s.is_processing) { $busy++ }
        }
        $state.Active = $busy

        if ($busy -le 0) {
            $state.Level = 'free'
        } elseif ($busy -ge $arr.Count) {
            $state.Level = 'busy'
        } else {
            $state.Level = 'partial'
        }

        if (-not $state.Model) {
            try {
                $props = Invoke-RestMethod -Uri ("http://{0}:{1}/props" -f $Node.Ip, $p) -TimeoutSec 3 -UserAgent 'llm-tray'
                if ($props.model_path) { $state.Model = Split-Path -Leaf ([string]$props.model_path) }
            } catch { }
        }
        return $state
    }

    if ($state.Slots -gt 0) { $state.Level = 'free' }   # /slots muet mais le collecteur voit le serveur
    return $state
}

# ---------------------------------------------------------------- géométrie des pastilles
# Fonctions pures (aucun System.Drawing) : testables depuis Linux, cf. windows/tests.

# Grille carrée 2x2 pour l'icône : Windows réduit l'image à 16x16 en gardant le ratio, donc une
# image carrée donne des pastilles 2x plus grandes qu'une rangée de 4.
function Get-ChipGrid {
    param([string[]]$Letters, [string[]]$HexColors, [int]$Size = 32, [int]$Cols = 2)

    $out = @()
    $count = $Letters.Count
    if ($count -lt 1) { return $out }
    if ($Cols -lt 1) { $Cols = 1 }
    if ($Cols -gt $count) { $Cols = $count }
    $rows = [int][math]::Ceiling($count / [double]$Cols)
    $cell = [int][math]::Floor($Size / [math]::Max($Cols, $rows))
    if ($cell -lt 1) { $cell = 1 }

    for ($i = 0; $i -lt $count; $i++) {
        $col = $i % $Cols
        $row = [int][math]::Floor($i / $Cols)
        # 1 px d'écart entre pastilles (sauf dernière colonne/ligne) pour rester lisible à 16 px
        $w = $cell
        if ($col -lt ($Cols - 1)) { $w = $cell - 1 }
        $h = $cell
        if ($row -lt ($rows - 1)) { $h = $cell - 1 }
        $out += [pscustomobject]@{
            Letter = [string]$Letters[$i]
            Color  = [string]$HexColors[$i]
            X      = $col * $cell
            Y      = $row * $cell
            Width  = $w
            Height = $h
        }
    }
    return $out
}

# Rangée horizontale pour le HUD : chaque pastille a la largeur demandée (30 px par défaut).
# -Counts : compteur « actifs/total » affiché SOUS la lettre (ex. « 2/3 ») ; élément $null =
# pastille sans compteur (machine hors ligne). Sans -Counts : lettres seules (comportement
# historique — l'icône de zone de notification 16 px n'a pas la place pour un compteur).
function Get-ChipRow {
    param([string[]]$Letters, [string[]]$HexColors, [int]$Chip = 30, [int]$Gap = 4, [int]$Pad = 3, [string[]]$Counts = $null)

    $out = @()
    for ($i = 0; $i -lt $Letters.Count; $i++) {
        # ⚠️ Variable $pastille, pas $chip : PowerShell est insensible à la casse —
        # $chip heurterait le paramètre [int]$Chip (l'écraserait, crash à l'itération suivante).
        $pastille = [pscustomobject]@{
            Letter = [string]$Letters[$i]
            Color  = [string]$HexColors[$i]
            X      = $Pad + $i * ($Chip + $Gap)
            Y      = $Pad
            Width  = $Chip
            Height = $Chip
        }
        if ($null -ne $Counts) {
            $count = $null
            if ($i -lt $Counts.Count) { $count = [string]$Counts[$i] }
            $pastille | Add-Member -NotePropertyName 'Count' -NotePropertyValue $count
        }
        $out += $pastille
    }
    return $out
}

function Get-RowSize {
    param([int]$Count, [int]$Chip = 30, [int]$Gap = 4, [int]$Pad = 3)
    if ($Count -lt 1) { $Count = 1 }
    return [pscustomobject]@{
        Width  = 2 * $Pad + $Count * $Chip + ($Count - 1) * $Gap
        Height = 2 * $Pad + $Chip
    }
}

# ---------------------------------------------------------------- rendu
function Draw-Chips {
    param([System.Drawing.Graphics]$Gfx, $Chips)

    $Gfx.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $Gfx.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $Gfx.Clear([System.Drawing.Color]::Transparent)

    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = [System.Drawing.StringAlignment]::Center
    $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center

    foreach ($c in $Chips) {
        $color = [System.Drawing.ColorTranslator]::FromHtml($c.Color)
        $chipBrush = New-Object System.Drawing.SolidBrush -ArgumentList $color
        $rect = New-Object System.Drawing.RectangleF -ArgumentList ([float]$c.X), ([float]$c.Y), ([float]$c.Width), ([float]$c.Height)
        $Gfx.FillRectangle($chipBrush, $rect)
        $chipBrush.Dispose()

        # lettre blanche : lisible sur les 4 couleurs, en thème clair comme sombre
        $textBrush = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::White)
        $minSide = [math]::Min($c.Width, $c.Height)

        # compteur de slots (ex. « 2/3 ») sous la lettre : seulement si la pastille le porte
        # ET qu'il y a la place (>= 20 px de petit côté) — l'icône 16 px reste lettre seule.
        $hasCount = ($c.PSObject.Properties.Name -contains 'Count') -and $c.Count -and ($minSide -ge 20)
        if ($hasCount) {
            $letterPx = [math]::Floor($minSide * 0.46); if ($letterPx -lt 6) { $letterPx = 6 }
            $countPx = [math]::Floor($minSide * 0.28); if ($countPx -lt 5) { $countPx = 5 }
            $letterRect = New-Object System.Drawing.RectangleF -ArgumentList ([float]$c.X), ([float]$c.Y), ([float]$c.Width), ([float]($c.Height * 0.60))
            $countRect = New-Object System.Drawing.RectangleF -ArgumentList ([float]$c.X), ([float]($c.Y + $c.Height * 0.58)), ([float]$c.Width), ([float]($c.Height * 0.42))
            $fontLetter = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', ([float]$letterPx), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
            $Gfx.DrawString([string]$c.Letter, $fontLetter, $textBrush, $letterRect, $fmt)
            $fontLetter.Dispose()
            $fontCount = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', ([float]$countPx), ([System.Drawing.FontStyle]::Regular), ([System.Drawing.GraphicsUnit]::Pixel)
            $Gfx.DrawString([string]$c.Count, $fontCount, $textBrush, $countRect, $fmt)
            $fontCount.Dispose()
        } else {
            $px = [float]([math]::Floor($minSide * 0.68))
            if ($px -lt 5) { $px = 5 }
            $font = New-Object System.Drawing.Font -ArgumentList 'Segoe UI', $px, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
            $Gfx.DrawString($c.Letter, $font, $textBrush, $rect, $fmt)
            $font.Dispose()
        }
        $textBrush.Dispose()
    }
    $fmt.Dispose()
}

function New-StatusIcon {
    param([string[]]$Letters, [string[]]$HexColors)

    $px = $Script:IconPx
    $bmp = New-Object System.Drawing.Bitmap -ArgumentList $px, $px
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    Draw-Chips -Gfx $gfx -Chips (Get-ChipGrid -Letters $Letters -HexColors $HexColors -Size $px -Cols 2)
    $gfx.Dispose()

    $handle = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($handle)
    $copy = $icon.Clone()                                  # clone indépendant du handle
    [LlmTrayIconTools]::DestroyIcon($handle) | Out-Null     # sinon fuite de handle à chaque cycle
    $icon.Dispose()
    $bmp.Dispose()
    return $copy
}

function New-HudBitmap {
    param([string[]]$Letters, [string[]]$HexColors, [int]$Chip = 30, [string[]]$Counts = $null)

    $size = Get-RowSize -Count $Letters.Count -Chip $Chip
    $bmp = New-Object System.Drawing.Bitmap -ArgumentList $size.Width, $size.Height
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    Draw-Chips -Gfx $gfx -Chips (Get-ChipRow -Letters $Letters -HexColors $HexColors -Chip $Chip -Counts $Counts)
    $gfx.Dispose()
    return $bmp
}

# ---------------------------------------------------------------- interface
$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Visible = $true
$notify.Icon = New-StatusIcon -Letters @($Script:Nodes | ForEach-Object { $_.Letter }) -HexColors @('#6B7280', '#6B7280', '#6B7280', '#6B7280')

# HUD : fenêtre sans bordure, toujours au premier plan, 4 grosses lettres colorées.
$hud = $null
$hudBox = $null
$hudTip = $null
$Script:HudW = 0
$Script:HudH = 0
if (-not $NoHud) {
    $letters0 = @($Script:Nodes | ForEach-Object { $_.Letter })
    $size0 = Get-RowSize -Count $letters0.Count -Chip $HudChip
    $Script:HudW = $size0.Width
    $Script:HudH = $size0.Height

    $hud = New-Object System.Windows.Forms.Form
    $hud.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $hud.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $hud.TopMost = $true
    $hud.ShowInTaskbar = $false
    $hud.Text = 'LLM locaux'
    $hud.BackColor = [System.Drawing.Color]::FromArgb(18, 18, 20)
    $hud.ClientSize = New-Object System.Drawing.Size -ArgumentList $Script:HudW, $Script:HudH

    $hudBox = New-Object System.Windows.Forms.PictureBox
    $hudBox.Location = New-Object System.Drawing.Point -ArgumentList 0, 0
    $hudBox.Size = New-Object System.Drawing.Size -ArgumentList $Script:HudW, $Script:HudH
    $hudBox.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Normal
    $hudBox.BackColor = [System.Drawing.Color]::Transparent
    [void]$hud.Controls.Add($hudBox)
    $hudTip = New-Object System.Windows.Forms.ToolTip
    $hudTip.SetToolTip($hudBox, 'LLM locaux')

    # position : celle mémorisée, sinon coin bas-droit de la zone de travail (juste au-dessus de
    # la barre des tâches, donc près de l'horloge sans rien masquer)
    $placed = $false
    if (Test-Path $Script:HudPath) {
        try {
            $saved = Get-Content -Path $Script:HudPath -Raw | ConvertFrom-Json
            $sx = 0
            $sy = 0
            if ([int]::TryParse([string]$saved.x, [ref]$sx) -and [int]::TryParse([string]$saved.y, [ref]$sy)) {
                $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
                # ne restaurer que si la position est encore visible (écran débranché, résolution changée)
                if ($sx -gt ($screen.Left - $Script:HudW + 40) -and $sx -lt $screen.Right -and
                    $sy -gt ($screen.Top - $Script:HudH + 40) -and $sy -lt $screen.Bottom) {
                    $hud.Location = New-Object System.Drawing.Point -ArgumentList $sx, $sy
                    $placed = $true
                }
            }
        } catch { }
    }
    if (-not $placed) {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $hud.Location = New-Object System.Drawing.Point -ArgumentList ([int]($wa.Right - $Script:HudW - 12)), ([int]($wa.Bottom - $Script:HudH - 12))
    }
}

# ---------------------------------------------------------------- menu (structure figée)
# ⚠️ Ne JAMAIS vider/recréer les entrées à chaque cycle : le rafraîchissement passe toutes les 5 s et
# un clic sur « Masquer le bandeau » tombait sur un ToolStripMenuItem détruit entre l'ouverture du menu
# et le clic → le menu semblait ne rien faire (constaté par Gabriel, 10/2026). Ici la structure est
# construite une seule fois au démarrage ; Update-MenuTexts ne change que les libellés.
$menu = New-Object System.Windows.Forms.ContextMenuStrip

$Script:MenuNodeItems = @()
foreach ($n in $Script:Nodes) {
    $item = New-Object System.Windows.Forms.ToolStripMenuItem
    $item.Text = $n.Letter
    $item.Enabled = $false
    [void]$menu.Items.Add($item)
    $Script:MenuNodeItems += $item
}

$Script:MenuSummary = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuSummary.Enabled = $false
[void]$menu.Items.Add($Script:MenuSummary)

$Script:MenuQueue = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuQueue.Enabled = $false
[void]$menu.Items.Add($Script:MenuQueue)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$Script:MenuDashboard = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuDashboard.Text = 'Ouvrir le dashboard'
$Script:MenuDashboard.Add_Click({ Start-Process $DashboardUrl })
[void]$menu.Items.Add($Script:MenuDashboard)

$Script:MenuQueueOpen = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuQueueOpen.Text = 'Ouvrir la file de prompts'
$Script:MenuQueueOpen.Add_Click({ Start-Process $QueueUrl })
[void]$menu.Items.Add($Script:MenuQueueOpen)

$Script:MenuRefresh = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuRefresh.Text = 'Rafraîchir'
$Script:MenuRefresh.Add_Click({ Update-Interface })
[void]$menu.Items.Add($Script:MenuRefresh)

$Script:MenuToggle = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuToggle.Text = 'Masquer le bandeau de lettres'
$Script:MenuToggle.Add_Click({
        if ($hud) {
            $hud.Visible = -not $hud.Visible
            if ($hud.Visible) {
                $Script:MenuToggle.Text = 'Masquer le bandeau de lettres'
            } else {
                $Script:MenuToggle.Text = 'Afficher le bandeau de lettres'
            }
        }
    })
[void]$menu.Items.Add($Script:MenuToggle)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$Script:MenuQuit = New-Object System.Windows.Forms.ToolStripMenuItem
$Script:MenuQuit.Text = 'Quitter'
$Script:MenuQuit.Add_Click({
        $notify.Visible = $false
        [System.Windows.Forms.Application]::Exit()
    })
[void]$menu.Items.Add($Script:MenuQuit)

$notify.ContextMenuStrip = $menu
if ($hud) {
    $hud.ContextMenuStrip = $menu
    $hudBox.ContextMenuStrip = $menu
}

function Save-HudPosition {
    if (-not $hud) { return }
    try {
        $payload = '{"x":' + $hud.Left + ',"y":' + $hud.Top + '}'
        [System.IO.File]::WriteAllText($Script:HudPath, $payload, (New-Object System.Text.UTF8Encoding $false))
    } catch { }
}

$Script:Refreshing = $false

function Set-Tooltip {
    param([string]$Text)
    # NotifyIcon.Text est limité à 63 caractères : dépasser lève une exception.
    if ($Text.Length -gt 63) { $Text = $Text.Substring(0, 60) + '…' }
    $notify.Text = $Text
    if ($hudTip) { $hudTip.SetToolTip($hudBox, $Text) }
}

function Update-MenuTexts {
    param($Nodes, [int]$QRun, [int]$QWait, [bool]$QueueOk)

    for ($i = 0; $i -lt $Nodes.Count -and $i -lt $Script:MenuNodeItems.Count; $i++) {
        $n = $Nodes[$i]
        $label = '{0} · {1} — {2}' -f $n.Letter, $n.Label, $Script:LevelText[$n.Level]
        if ($n.Level -ne 'off') {
            $label += (' · {0}/{1}' -f $n.Active, $n.Slots)
            if ($null -ne $n.CtxPct) {
                # dernier prompt traité : « < 1 % » quand c'est infime, jamais « 0 % » trompeur
                if ($n.CtxPct -gt 0 -and $n.CtxPct -lt 1) { $label += ' · ctx < 1 %' }
                else { $label += (' · ctx {0} %' -f [int][math]::Round($n.CtxPct)) }
            }
            if ($n.Queued -gt 0) { $label += (' · ⏳ file {0}' -f $n.Queued) }
            $model = $n.Model
            if (-not $model) { $model = '?' }
            if ($model.Length -gt 34) { $model = $model.Substring(0, 31) + '…' }
            $label += (' · ' + $model)
        }
        $Script:MenuNodeItems[$i].Text = $label
    }

    $online = 0
    $active = 0
    $capacity = 0
    foreach ($n in $Nodes) {
        if ($n.Level -ne 'off') {
            $online++
            $active += $n.Active
            $capacity += $n.Slots
        }
    }
    $summaryText = 'Aucun LLM local en ligne'
    if ($online -gt 0) {
        $summaryText = '{0} tâche(s) en cours · {1} slot(s) sur {2} serveur(s)' -f $active, $capacity, $online
    }
    $Script:MenuSummary.Text = $summaryText

    $qLabel = 'File de prompts : injoignable'
    if ($QueueOk) {
        if ($QRun -or $QWait) {
            $qLabel = 'File : {0} en cours, {1} en attente' -f $QRun, $QWait
        } else {
            $qLabel = 'File de prompts : vide'
        }
    }
    $Script:MenuQueue.Text = $qLabel
}

function Update-Interface {
    # ne rien rafraîchir pendant qu'un menu est ouvert (sinon le menu se referme sous le curseur)
    if ($Script:Refreshing -or $menu.Visible) { return }
    $Script:Refreshing = $true
    $Script:CycleSummary = ''
    $Script:CycleError = ''
    try {
        # UNE requête pour les trois machines (le dashboard sonde /slots + /status en parallèle).
        $occ = Get-Json -Path '/api/llm-occupancy'
        $byId = @{}
        if ($occ -and $occ.nodes) {
            foreach ($o in @($occ.nodes)) {
                if ($o -and $o.id) { $byId[[string]$o.id] = $o }
            }
        }

        $nodes = @()
        foreach ($n in $Script:Nodes) {
            $key = $Script:OccIds[$n.Id]
            $occNode = $null
            if ($key -and $byId.ContainsKey($key)) { $occNode = $byId[$key] }
            $nodes += Get-NodeState -Node $n -OccNode $occNode
        }
        $bits = @()
        foreach ($n in $nodes) { $bits += ('{0}={1}({2}/{3})' -f $n.Letter, $n.Level, $n.Active, $n.Slots) }
        $Script:CycleSummary = ($bits -join ' ')

        $colors = @()
        $letters = @()
        $counts = @()
        $short = @()
        foreach ($n in $nodes) {
            $colors += $Script:LevelColor[$n.Level]
            $letters += [string]$n.Letter
            if ($n.Level -eq 'off') {
                $short += ('{0} off' -f $n.Letter)
                $counts += $null                      # hors ligne : lettre seule sur le bandeau
            } else {
                $short += ('{0} {1}/{2}' -f $n.Letter, $n.Active, $n.Slots)
                $counts += ('{0}/{1}' -f $n.Active, $n.Slots)   # compteur sous la lettre du HUD
            }
        }

        $newIcon = New-StatusIcon -Letters $letters -HexColors $colors
        $oldIcon = $notify.Icon
        $notify.Icon = $newIcon
        if ($oldIcon) { $oldIcon.Dispose() }

        if ($hud) {
            $newBmp = New-HudBitmap -Letters $letters -HexColors $colors -Counts $counts -Chip $HudChip
            $oldBmp = $hudBox.Image
            $hudBox.Image = $newBmp
            if ($oldBmp) { $oldBmp.Dispose() }
        }
        Set-Tooltip ('LLM locaux · ' + ($short -join ' · '))

        $queue = Get-Json -Path '/api/stats' -Kind 'queue'
        $qRun = 0
        $qWait = 0
        if ($queue -and $queue.counts) {
            if ($queue.counts.in_progress) { $qRun = [int]$queue.counts.in_progress }
            if ($queue.counts.pending) { $qWait = [int]$queue.counts.pending }
        }
        Update-MenuTexts -Nodes $nodes -QRun $qRun -QWait $qWait -QueueOk ($null -ne $queue)
    } catch {
        $Script:CycleError = ' ERREUR=' + $_.Exception.Message
        Set-Tooltip ('LLM locaux — erreur : ' + $_.Exception.Message)
    } finally {
        $Script:Refreshing = $false
        # une ligne par cycle : heure, état par nœud, erreur éventuelle (jamais silencieux)
        Write-TrayLog ('cycle ' + $Script:CycleSummary + $Script:CycleError)
    }
}

$notify.Add_MouseClick({
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Start-Process $DashboardUrl }
    })

if ($hud) {
    # déplacement à la souris (position mémorisée au relâchement) — la fenêtre n'a ni bordure ni
    # barre de titre, donc tout le déplacement passe par le PictureBox
    $Script:DragOn = $false
    $Script:DragCursor = $null
    $Script:DragOrigin = $null

    $hudBox.Add_MouseDown({
            param($sender, $eventArgs)
            if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
                $Script:DragOn = $true
                $Script:DragCursor = [System.Windows.Forms.Cursor]::Position
                $Script:DragOrigin = $hud.Location
            }
        })
    $hudBox.Add_MouseMove({
            param($sender, $eventArgs)
            if ($Script:DragOn) {
                $p = [System.Windows.Forms.Cursor]::Position
                $nx = $Script:DragOrigin.X + ($p.X - $Script:DragCursor.X)
                $ny = $Script:DragOrigin.Y + ($p.Y - $Script:DragCursor.Y)
                $hud.Location = New-Object System.Drawing.Point -ArgumentList $nx, $ny
            }
        })
    $hudBox.Add_MouseUp({
            param($sender, $eventArgs)
            if ($Script:DragOn) {
                $Script:DragOn = $false
                Save-HudPosition
            }
        })
    $hudBox.Add_DoubleClick({ Start-Process $DashboardUrl })

    $hud.Show()
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = [Math]::Max(2, $IntervalSec) * 1000
$timer.Add_Tick({ Update-Interface })
$timer.Start()

Write-TrayLog ('demarrage intervalle={0}s cibles={1}' -f $IntervalSec, $DashboardFallback)
Update-Interface

if ($SelfTest) {
    # Verifie sans souris : bandeau visible, bascule masquer/afficher effective, menu non reconstruit.
    $i = $Script:Nodes.Count          # index du resume dans le menu
    $visible0 = $false
    if ($hud) { $visible0 = $hud.Visible }
    $count0 = $menu.Items.Count
    $ref0 = [object]::ReferenceEquals($Script:MenuSummary, $menu.Items[$i])
    Update-Interface
    $ref1 = [object]::ReferenceEquals($Script:MenuSummary, $menu.Items[$i])
    $Script:MenuToggle.PerformClick()
    Start-Sleep -Milliseconds 300
    $hidden = $false
    if ($hud) { $hidden = -not $hud.Visible }
    $labelHidden = $Script:MenuToggle.Text
    $Script:MenuToggle.PerformClick()
    Start-Sleep -Milliseconds 300
    $shown = $false
    if ($hud) { $shown = $hud.Visible }
    'selftest bandeau_au_demarrage=' + $visible0 + ' masque=' + $hidden + ' reaffiche=' + $shown +
        ' libelle_masque=' + $labelHidden + ' items=' + $count0 + '->' + $menu.Items.Count +
        ' meme_objet=' + ($ref0 -and $ref1)
    $ok = $visible0 -and $hidden -and $shown -and $ref0 -and $ref1 -and ($menu.Items.Count -eq $count0)
    $notify.Visible = $false
    $notify.Dispose()
    if ($hud) { $hud.Dispose() }
    if ($ok) { exit 0 }
    exit 1
}

[System.Windows.Forms.Application]::Run()

$timer.Stop()
$notify.Visible = $false
$notify.Dispose()
if ($hud) { $hud.Dispose() }
