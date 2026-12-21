# Arbeits-Teil der App: läuft im Hintergrund, spricht über $S (synchronisierte Hashtable) mit dem Fenster.
# Drei Stufen laufen gleichzeitig, jede in ihrem eigenen Thread:
#   Holen (Quelle -> lokal)  ->  Komprimieren (GPU)  ->  Hochladen + Prüfen (lokal -> Ziel)
# Jede Kopie wird per SHA256 geprüft: beim Holen mitgerechnet, nach dem Hochladen vom Ziel zurückgelesen.
param($S)
$ErrorActionPreference = 'Stop'

$common = @'
$ErrorActionPreference = 'Stop'
$Inv  = [Globalization.CultureInfo]::InvariantCulture
$Temp = $S.TempDir
$script:enc    = $null
$script:swEnc  = [Diagnostics.Stopwatch]::StartNew()
$script:swCopy = [Diagnostics.Stopwatch]::StartNew()

function Log($t) { $S.Log.Enqueue(('[{0:HH:mm:ss}] {1}' -f (Get-Date), $t)) }
function ToD($x) { $v = 0.0; if ([double]::TryParse([string]$x, [Globalization.NumberStyles]::Float, $Inv, [ref]$v)) { $v } else { 0.0 } }
function Q($a) { '"' + $a + '"' }
function GB($b) { '{0:N2} GB' -f ($b / 1GB) }
function Fmt-Dur([double]$s) { $t = [TimeSpan]::FromSeconds([math]::Max(0, $s)); if ($t.TotalHours -ge 1) { '{0}h {1:00}min' -f [int][math]::Floor($t.TotalHours), $t.Minutes } else { '{0}min {1:00}s' -f $t.Minutes, $t.Seconds } }
function Frames($p) { $r = (& ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 $p) -join ''; if ($r -match '\d+') { [int]$matches[0] } else { 0 } }   # DJI liefert "186," mit Komma
function Dur($p) { ToD ((& ffprobe -v error -show_entries format=duration -of csv=p=0 $p) -join '') }
function Set-Times($path, $job) { $i = [IO.FileInfo]$path; $i.CreationTime = $job.CT; $i.LastWriteTime = $job.WT }
function Remove-Quiet($p) { if ($p) { try { [IO.File]::Delete($p) } catch {} } }
function Add-Stat($k, $v) { [Threading.Monitor]::Enter($S.SyncRoot); try { $S[$k] += $v } finally { [Threading.Monitor]::Exit($S.SyncRoot) } }
# Tempo in MB/s je Laufwerk bzw. GPU-Preset. Gleitender Mittelwert, bleibt nur lokal in tempo.json (keine Dateinamen).
function Speed($key, $default) { $v = $S.Tempo[$key]; if ($v) { [double]$v } else { [double]$default } }
function Add-Speed($key, $bytes, $secs) {
    if ($bytes -lt 50MB -or $secs -le 0) { return }
    $v = $bytes / 1MB / $secs; $old = $S.Tempo[$key]
    $S.Tempo[$key] = [math]::Round($(if ($old) { 0.7 * $old + 0.3 * $v } else { $v }), 1)
}
function Hex($sha) { [BitConverter]::ToString($sha.Hash) -replace '-', '' }

function Show-Progress($stage, $job, $what, $done, $total) {
    if ($script:swCopy.ElapsedMilliseconds -lt 500) { return }
    $script:swCopy.Restart()
    $S[$stage] = "{0}`t{1}`t{2:N0} %`t{3:N2} / {4}" -f $job.Name, $what, (100.0 * $done / [math]::Max([double]1, [double]$total)), ($done / 1GB), (GB $total)
}

# Kopiert mit Fortschritt und rechnet dabei SHA256 der gelesenen Daten mit.
# Schreibt erst "<ziel>.part" und benennt erst nach Größenprüfung um. Gibt den Hash zurück.
function Copy-WithProgress($from, $to, $stage, $job, $what, [bool]$stopOnPause = $false) {
    $part = "$to.part"
    $sha = [Security.Cryptography.SHA256]::Create()
    $src = [IO.File]::OpenRead($from)
    try {
        $dst = [IO.File]::Create($part)
        try {
            $buf = New-Object byte[] 4194304; $total = $src.Length; $done = 0
            while (($n = $src.Read($buf, 0, $buf.Length)) -gt 0) {
                if ($S.Cancel) { throw 'Abgebrochen' }
                if ($stopOnPause -and $S.Pause) { throw 'PAUSE' }
                [void]$sha.TransformBlock($buf, 0, $n, $null, 0)
                $dst.Write($buf, 0, $n); $done += $n
                Show-Progress $stage $job $what $done $total
            }
        } finally { $dst.Dispose() }
    } catch { Remove-Quiet $part; throw } finally { $src.Dispose() }
    [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
    if (([IO.FileInfo]$part).Length -ne ([IO.FileInfo]$from).Length) { Remove-Quiet $part; throw "Kopie unvollständig: $to" }
    if ([IO.File]::Exists($to)) { [IO.File]::Delete($to) }
    [IO.File]::Move($part, $to)
    $S[$stage] = ''
    Hex $sha
}

# SHA256 einer Datei. Am Ziel ungepuffert gelesen, damit wirklich vom Datenträger/NAS gelesen wird und nicht aus dem Cache.
function Hash-File($p, $stage, $job, $what) {
    foreach ($nobuf in @($true, $false)) {
        $sha = [Security.Cryptography.SHA256]::Create(); $fs = $null
        try {
            $fs = if ($nobuf) { New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, [int]1, [IO.FileOptions]([Enum]::ToObject([IO.FileOptions], 0x20000000))) } else { [IO.File]::OpenRead($p) }
            $buf = New-Object byte[] 4194304; $total = $fs.Length; $done = 0
            while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
                if ($S.Cancel) { throw 'Abgebrochen' }
                [void]$sha.TransformBlock($buf, 0, $n, $null, 0); $done += $n
                Show-Progress $stage $job $what $done $total
            }
            [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
            $S[$stage] = ''
            return (Hex $sha)
        } catch {
            if ($S.Cancel -or -not $nobuf) { throw }      # ungepuffert nicht möglich -> normal lesen
        } finally { if ($fs) { $fs.Dispose() } }
    }
}

function Fail($job, $err) {
    if ($S.Cancel) { throw $err }
    $msg = if ($err -is [Management.Automation.ErrorRecord]) { $err.Exception.Message } else { [string]$err }
    $job.Failed = $true; $job.Status = 'FEHLER: ' + $msg
    Log "FEHLER bei $($job.Name): $msg"
    if ($script:enc -and [object]::ReferenceEquals($script:enc.Job, $job)) { try { $script:enc.Proc.Kill() } catch {}; $script:enc = $null; $S.TxtEnc = '' }
    Remove-Quiet $job.Out; Remove-Quiet $job.Local
    Add-Stat 'CountFail' 1
}

# Trägt die Datei in die Liste eines Stapel-Skripts ein, damit es sie nicht noch mal komprimiert.
function Record-Batch($job) {
    if (-not $S.BatchState -or -not $S.Backup -or $job.OnlyBackup) { return }
    $root = $S.BatchSrc.TrimEnd('\'); $b = $S.BackupDir.TrimEnd('\')
    if (-not ($b -eq $root -or $b.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))) { return }
    $sub = $b.Substring($root.Length).TrimStart('\')
    $expect = if ($sub) { Join-Path $S.BatchDst $sub } else { $S.BatchDst }
    if ($S.CompDir.TrimEnd('\') -ne $expect.TrimEnd('\')) { return }
    $rel = if ($sub) { "$sub\$($job.Name)" } else { $job.Name }
    $rec = [ordered]@{ rel = $rel; modus = $job.Mode; grund = $job.Grund; src_bytes = $job.Size; out_bytes = $job.OutBytes; dauer_video_s = 0; sekunden = [math]::Round(((Get-Date) - $job.T0).TotalSeconds, 1); qp = [int]$S.QP; preset = $S.Preset; fertig = (Get-Date).ToString('s'); quelle = $S.AppName }
    New-Item -ItemType Directory -Force (Split-Path $S.BatchState) | Out-Null
    [IO.File]::AppendAllText($S.BatchState, ($rec | ConvertTo-Json -Compress) + "`r`n", (New-Object Text.UTF8Encoding $false))
}
'@

# ---------------- Stufe 1: Holen (eigener Thread) ----------------
$fetchCode = @'
function Fetch($job) {
    $job.T0 = Get-Date
    $job.Local = Join-Path $Temp ('{0:0000}_{1}' -f $job.Index, $job.Name)
    $job.InTemp = $true; $job.NeedOut = -not $job.OnlyBackup
    $job.Status = 'wird geholt'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $job.SrcHash = Copy-WithProgress $job.Src $job.Local 'TxtCopy' $job 'holen' $true }
    catch { $job.InTemp = $false; throw }
    Add-Speed ('holen ' + [IO.Path]::GetPathRoot($job.Src)) $job.Size $sw.Elapsed.TotalSeconds
    Add-Stat 'BusyCopy' $sw.Elapsed.TotalSeconds
}
# Passt die Datei (und ihr Encode) noch auf die lokale Platte? Ist dort nichts von uns, wird es immer versucht.
function Has-Room($job) {
    $mine = @($S.Work | Where-Object { $_.InTemp -and -not $_.Done -and -not $_.Failed })
    if (-not $mine) { return $true }
    try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($Temp))).AvailableFreeSpace } catch { return $true }
    foreach ($m in $mine) { if ($m.NeedOut) { $free -= $m.Size } }
    ($free - $job.Size * $(if ($job.OnlyBackup) { 1 } else { 2 })) -gt 5GB
}
# Wählt die nächste Datei: Zuerst muss die GPU ein Video in Reserve haben, dazwischen kommen "nur sichern"-Dateien dran.
# Gibt $null zurück, wenn gerade genug vorgeholt ist.
function Next-Job($toEnc, $toBk) {
    $q = $S.EncQ.Count; $up = $S.UpQ.Count
    $encOk = $toEnc.Count -gt 0 -and $q -lt 2 -and $up -lt 4
    if ($encOk -and $q -eq 0) { return $toEnc[0] }
    if ($toBk.Count -gt 0 -and $up -lt 2) {
        if ($toEnc.Count -eq 0) { return $toBk[0] }
        # So lange ist die GPU noch versorgt. In dieser Zeit müssen die Sicherung und das nächste Video geholt sein.
        $read = $S.ReadSpeed * 1MB
        $left = [double]$S.EncLeft; foreach ($x in $S.EncQ.ToArray()) { $left += $x.Size / ($S.GpuSpeed * 1MB) }
        $fit = $toBk | Where-Object { ($_.Size + $toEnc[0].Size) / $read -le $left } | Sort-Object { $_.Size } -Descending | Select-Object -First 1
        if ($fit) { return $fit }
        if (-not $encOk) { return ($toBk | Sort-Object { $_.Size } | Select-Object -First 1) }
    }
    if ($encOk) { return $toEnc[0] }
    $null
}
try {
    $toEnc = New-Object Collections.ArrayList; $toBk = New-Object Collections.ArrayList
    foreach ($job in $S.Work) { if ($job.OnlyBackup) { [void]$toBk.Add($job) } else { [void]$toEnc.Add($job) } }
    while ($toEnc.Count + $toBk.Count -gt 0) {
        if ($S.Cancel -or $S.EncDone) { return }
        $job = if ($S.Pause) { $null } else { Next-Job $toEnc $toBk }
        if (-not $job -or -not (Has-Room $job)) { Start-Sleep -Milliseconds 300; continue }
        try {
            Fetch $job
            if ($job.OnlyBackup) { $job.Status = 'geholt, wartet auf Upload'; $S.UpQ.Enqueue($job) }
            else { $job.Status = 'geholt, wartet auf GPU'; $S.EncQ.Enqueue($job) }
        } catch {
            if ($_.Exception.Message -eq 'PAUSE') { Remove-Quiet $job.Local; $job.Status = 'wartet'; continue }
            Fail $job $_
        }
        if ($job.OnlyBackup) { $toBk.Remove($job) } else { $toEnc.Remove($job) }
    }
} catch {} finally { $S.TxtCopy = ''; $S.FetchDone = $true }
'@

# ---------------- Stufe 3: Hochladen + Prüfen (eigener Thread) ----------------
$upCode = @'
function Upload-Verified($from, $dir, $job, $expect) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    $t = Join-Path $dir $job.Name
    $h = Copy-WithProgress $from $t 'TxtUp' $job 'hochladen'
    if ($expect -and $h -ne $expect) { Remove-Quiet $t; throw 'lokale Zwischenkopie beschädigt (Prüfsumme)' }
    Set-Times $t $job
    $job.Status = 'wird geprüft'
    if ((Hash-File $t 'TxtUp' $job 'prüfen') -ne $h) { Remove-Quiet $t; throw "Prüfsumme am Ziel stimmt nicht: $t" }
    $t
}
function Finish($job) {
    $job.Status = 'wird hochgeladen'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($job.OnlyBackup -or $S.Backup) { [void](Upload-Verified $job.Local $S.BackupDir $job $job.SrcHash) }
    if ($job.OnlyBackup) { $job.OutBytes = $job.Size }
    else {
        $exp = if ($job.Mode -eq 'kopiert') { $job.SrcHash } else { $null }
        $t = Upload-Verified $job.Result $S.CompDir $job $exp
        $job.OutBytes = ([IO.FileInfo]$t).Length
        Record-Batch $job
    }
    $sent = $job.OutBytes; if (-not $job.OnlyBackup -and $S.Backup) { $sent += $job.Size }
    Add-Speed ('ziel ' + [IO.Path]::GetPathRoot($(if ($job.OnlyBackup) { $S.BackupDir } else { $S.CompDir }))) $sent $sw.Elapsed.TotalSeconds
    Add-Stat 'BusyUp' $sw.Elapsed.TotalSeconds
    Remove-Quiet $job.Out; Remove-Quiet $job.Local
    $job.Verified = $true; $job.Done = $true
    $how = if ($job.OnlyBackup) { 'gesichert' } elseif ($job.Mode -eq 'komprimiert') { 'komprimiert' } else { "kopiert ($($job.Grund))" }
    $job.Status = 'fertig: {0}  {1} -> {2}  (geprüft)' -f $how, (GB $job.Size), (GB $job.OutBytes)
    Add-Stat 'BytesDone' $job.Size; Add-Stat 'BytesOut' $job.OutBytes; Add-Stat 'CountDone' 1
    Log ('{0}: {1}, {2} -> {3} in {4}, Prüfsumme ok' -f $job.Name, $how, (GB $job.Size), (GB $job.OutBytes), (Fmt-Dur ((Get-Date) - $job.T0).TotalSeconds))
}
try {
    while ($true) {
        if ($S.Cancel) { return }
        $job = $null
        if ($S.UpQ.TryDequeue([ref]$job)) { try { Finish $job } catch { Fail $job $_ } }
        elseif ($S.EncDone -and $S.FetchDone -and $S.UpQ.IsEmpty) { return }
        else { Start-Sleep -Milliseconds 200 }
    }
} catch {} finally { $S.TxtUp = '' }
'@

. ([ScriptBlock]::Create($common))

# ---------------- Stufe 2: Komprimieren (dieser Thread) ----------------
function Poll-Encode {
    $e = $script:enc
    if (-not $e -or $script:swEnc.ElapsedMilliseconds -lt 700) { return }
    $script:swEnc.Restart()
    try {   # nur Anzeige: darf nie die eigentliche Arbeit abbrechen
        if (-not (Test-Path -LiteralPath $e.Prog)) { return }
        $pl = @(Get-Content -LiteralPath $e.Prog -Tail 12 -ErrorAction SilentlyContinue)
        $us = ([string]($pl | Where-Object { $_ -like 'out_time_us=*' } | Select-Object -Last 1)) -replace 'out_time_us=', ''
        $sp = ToD ((([string]($pl | Where-Object { $_ -like 'speed=*' } | Select-Object -Last 1)) -replace 'speed=', '' -replace 'x', '').Trim())
        if ($us -match '^\d+$' -and $e.Dur -gt 0) {
            $pos = [double]$us / 1e6; $pct = [math]::Min(100, 100 * $pos / $e.Dur)
            $eta = if ($sp -gt 0) { ($e.Dur - $pos) / $sp } else { 0 }
            if ($sp -gt 0) { $S.EncLeft = $eta }
            $e.Job.Status = 'wird komprimiert {0:N0} %' -f $pct
            $S.TxtEnc = "{0}`t{1:N2}x`t{2:N0} %`tnoch {3}" -f $e.Job.Name, $sp, $pct, (Fmt-Dur $eta)
        }
    } catch {}
}

function Start-Work($job) {
    $job.Result = $job.Local; $job.Mode = 'kopiert'; $job.Grund = ''
    $encode = $false; $dur = 0
    try {
        $j = ((& ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,r_frame_rate -show_entries format=duration,bit_rate:format_tags=encoder -of json $job.Local) -join '') | ConvertFrom-Json
        $vs = $j.streams[0]; $fps = 0
        if ($vs.r_frame_rate) { $p = $vs.r_frame_rate -split '/'; if ((ToD $p[1]) -gt 0) { $fps = (ToD $p[0]) / (ToD $p[1]) } }
        $mbps = (ToD $j.format.bit_rate) / 1e6; $dur = ToD $j.format.duration
        $isCam = ([string]$j.format.tags.encoder) -like 'DJI*'
        $encode = $isCam -and $mbps -ge $S.MinMbps -and $vs.codec_name -in @('hevc', 'h264') -and $fps -gt 0 -and $dur -gt 0
        if (-not $encode) { $job.Grund = if (-not $isCam) { 'kein Kamera-Original' } elseif ($mbps -lt $S.MinMbps) { 'niedrige Bitrate' } else { 'Format' } }
    } catch { $job.Grund = 'kein Video' }
    if (-not $encode) { return }

    $job.Out = Join-Path $Temp ('{0:0000}_out.mp4' -f $job.Index)
    $prog = Join-Path $Temp ('{0:0000}_progress.txt' -f $job.Index)
    $gop = [int][math]::Round($fps)
    $a = @('-hide_banner', '-nostdin', '-y', '-loglevel', 'error', '-progress', (Q $prog), '-hwaccel', 'd3d11va', '-i', (Q $job.Local),
        '-map', '0:v:0', '-map', '0:a:0?', '-c:v', 'hevc_amf', '-quality', $S.Preset, '-rc', 'cqp', '-qp_i', $S.QP, '-qp_p', $S.QP, '-bf', '0', '-g', $gop,
        '-profile:v', 'main10', '-pix_fmt', 'p010le', '-tag:v', 'hvc1', '-c:a', 'copy', '-map_metadata', '0', '-movflags', '+faststart', (Q $job.Out)) -join ' '
    $psi = New-Object Diagnostics.ProcessStartInfo 'ffmpeg', $a
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['FFREPORT'] = 'file=' + ((Join-Path $S.LogDir ([IO.Path]::GetFileNameWithoutExtension($job.Name) + '.log')) -replace '\\', '/' -replace ':', '\:') + ':level=16'
    $proc = [Diagnostics.Process]::Start($psi)
    try { $proc.PriorityClass = 'AboveNormal' } catch {}
    $script:enc = @{ Proc = $proc; Job = $job; Prog = $prog; Dur = $dur; SW = [Diagnostics.Stopwatch]::StartNew() }
    $S.EncLeft = $job.Size / ($S.GpuSpeed * 1MB)
    $job.Status = 'wird komprimiert 0 %'
}

function Wait-Work($job) {
    $e = $script:enc
    if (-not $e -or -not [object]::ReferenceEquals($e.Job, $job)) { return }
    while (-not $e.Proc.WaitForExit(500)) {
        if ($S.Cancel) { try { $e.Proc.Kill() } catch {}; throw 'Abgebrochen' }
        Poll-Encode
    }
    $e.Proc.WaitForExit()
    $script:enc = $null; $S.TxtEnc = ''; $S.EncLeft = 0
    Add-Stat 'BusyEnc' $e.SW.Elapsed.TotalSeconds
    Remove-Quiet $e.Prog
    if ($e.Proc.ExitCode -ne 0) { throw "ffmpeg Exitcode $($e.Proc.ExitCode) (Log in logs\)" }
    $fi = Frames $job.Local; $fo = Frames $job.Out
    $ok = if ($fi -gt 0 -and $fo -gt 0) { $fi -eq $fo } else { [math]::Abs((Dur $job.Out) - $e.Dur) -lt 0.1 }
    if (-not $ok) { throw "Frame-Anzahl stimmt nicht ($fo statt $fi)" }
    Add-Speed ('gpu ' + $S.Preset) $job.Size $e.SW.Elapsed.TotalSeconds
    if (([IO.FileInfo]$job.Out).Length -lt $job.Size) {
        $job.Result = $job.Out; $job.Mode = 'komprimiert'
        if (-not $S.Backup) { Remove-Quiet $job.Local }   # Platz schaffen, hochgeladen wird nur der Encode
    }
    else { $job.Grund = 'Encode nicht kleiner'; Remove-Quiet $job.Out }
}

# Prüft eine Datei, die schon aus einem früheren Durchlauf im Ziel liegt, bevor ihr Original von der Quelle gelöscht wird.
function Verify-Existing($job) {
    if (-not [IO.File]::Exists($job.Src)) { return $false }
    $o = Join-Path $S.BackupDir $job.Name; $c = Join-Path $S.CompDir $job.Name
    if ($S.BackupDir -and [IO.File]::Exists($o)) {
        if (([IO.FileInfo]$o).Length -ne $job.Size) { return $false }
        $prev = $job.Status; $job.Status = 'wird geprüft'
        try { return ((Hash-File $job.Src 'TxtUp' $job 'prüfen (Quelle)') -eq (Hash-File $o 'TxtUp' $job 'prüfen (Ziel)')) } finally { $job.Status = $prev }
    }
    if ($job.OnlyBackup -or $S.Backup -or -not [IO.File]::Exists($c)) { return $false }   # Original sollte gesichert sein, ist es aber nicht
    $fi = Frames $job.Src; $fo = Frames $c
    return ($fi -gt 0 -and $fi -eq $fo)
}

# Bringt die Videos zum Komprimieren in die Reihenfolge mit der kürzesten geschätzten Dauer.
# Kandidaten: wie ausgewählt und zwei nach der Johnson-Regel (auf drei Stufen erweitert, "CDS-Verfahren").
function Sort-Work($jobs, $read, $gpu, $dest) {
    $items = @(foreach ($j in $jobs) {
        $mb = $j.Size / 1MB; $out = 0.7 * $mb; if ($S.Backup) { $out += $mb }
        [pscustomobject]@{ Job = $j; F = $mb / $read; G = $mb / $gpu; U = $out / $dest }
    })
    if ($items.Count -lt 2) { return $jobs }
    function Johnson($a, $b) { @($items | Where-Object { (& $a) -lt (& $b) } | Sort-Object { & $a }) + @($items | Where-Object { (& $a) -ge (& $b) } | Sort-Object { & $b } -Descending) }
    $best = $null; $bestT = [double]::MaxValue
    foreach ($c in @($items), (Johnson { $_.F } { $_.U }), (Johnson { $_.F + $_.G } { $_.G + $_.U })) {
        $f = 0.0; $g = 0.0; $u = 0.0
        foreach ($x in $c) { $f += $x.F; $g = [math]::Max($g, $f) + $x.G; $u = [math]::Max($u, $g) + $x.U }
        if ($u -lt $bestT - 1) { $bestT = $u; $best = $c }
    }
    $best | ForEach-Object { $_.Job }
}

function New-Stage($code) {
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript("param(`$S)`n" + $common + "`n" + $code).AddArgument($S)
    @{ PS = $ps; H = $ps.BeginInvoke() }
}

# ---------------- Hauptablauf ----------------
if (-not ('CamOffloadNative.Power' -as [type])) {
    Add-Type -Namespace CamOffloadNative -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);'
}
[void][CamOffloadNative.Power]::SetThreadExecutionState([uint32]'0x80000001')   # PC bleibt wach, solange es läuft
New-Item -ItemType Directory -Force $Temp, $S.LogDir | Out-Null
Get-ChildItem -LiteralPath $Temp -File -Force | ForEach-Object { Remove-Quiet $_.FullName }

$work = New-Object Collections.ArrayList
foreach ($job in $S.Jobs) {
    $target = if ($job.OnlyBackup) { Join-Path $S.BackupDir $job.Name } else { Join-Path $S.CompDir $job.Name }
    if ([IO.File]::Exists($target)) { $job.Status = 'schon vorhanden, übersprungen'; $job.Done = $true; $job.Skipped = $true; $S.CountSkip++; $S.BytesDone += $job.Size; continue }
    $job.Status = 'wartet'; [void]$work.Add($job)
}
$S.Tempo = [hashtable]::Synchronized(@{}); $S.EncLeft = 0.0; $S.BusyCopy = 0.0; $S.BusyEnc = 0.0; $S.BusyUp = 0.0
if ($S.TempoFile -and (Test-Path -LiteralPath $S.TempoFile)) { try { (Get-Content -LiteralPath $S.TempoFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $S.Tempo[$_.Name] = [double]$_.Value } } catch {} }
# Startwerte gelten nur, bis der erste Durchlauf gemessen ist
$S.ReadSpeed = if ($work.Count) { Speed ('holen ' + [IO.Path]::GetPathRoot($work[0].Src)) 90 } else { 90 }
$S.GpuSpeed  = Speed ('gpu ' + $S.Preset) 22
$destSpeed   = if ($S.CompDir) { Speed ('ziel ' + [IO.Path]::GetPathRoot($S.CompDir)) 30 } else { 30 }
$S.Work = @(Sort-Work @($work | Where-Object { -not $_.OnlyBackup }) $S.ReadSpeed $S.GpuSpeed $destSpeed) + @($work | Where-Object { $_.OnlyBackup })
$swAll = [Diagnostics.Stopwatch]::StartNew()
$S.EncQ = New-Object 'Collections.Concurrent.ConcurrentQueue[object]'
$S.UpQ  = New-Object 'Collections.Concurrent.ConcurrentQueue[object]'
$S.FetchDone = $false; $S.EncDone = $false
Log ("{0} Dateien zu bearbeiten ({1}), {2} schon vorhanden. QP {3}, Preset {4}" -f $work.Count, (GB ($work | ForEach-Object { $_.Size } | Measure-Object -Sum).Sum), $S.CountSkip, $S.QP, $S.Preset)

$stages = @((New-Stage $fetchCode), (New-Stage $upCode))
$cancelled = $false
try {
    while ($true) {
        if ($S.Cancel) { throw 'Abgebrochen' }
        if ($S.Pause) { break }                         # aktuelles Video ist fertig -> anhalten
        $job = $null
        if (-not $S.EncQ.TryDequeue([ref]$job)) {
            if ($S.FetchDone -and $S.EncQ.IsEmpty) { break }
            Start-Sleep -Milliseconds 200; continue
        }
        if ($job.Failed) { continue }
        try {
            Start-Work $job; Wait-Work $job; $job.NeedOut = $false
            $job.Status = 'wartet auf Upload'; $S.UpQ.Enqueue($job)
        } catch { Fail $job $_ }
    }
} catch {
    $cancelled = $true; $S.Cancel = $true
} finally {
    $S.EncDone = $true
    if ($script:enc) { try { $script:enc.Proc.Kill() } catch {}; $script:enc = $null }
    $S.TxtEnc = ''
}

# auf Holen und Hochladen warten (Hochladen arbeitet seine Warteschlange noch ab)
while (@($stages | Where-Object { -not $_.H.IsCompleted }).Count -gt 0) { Start-Sleep -Milliseconds 200 }
foreach ($st in $stages) { foreach ($e in $st.PS.Streams.Error) { Log "FEHLER (intern): $e" }; $st.PS.Dispose() }

$left = $null
while ($S.EncQ.TryDequeue([ref]$left)) { Remove-Quiet $left.Local }
foreach ($j in $work) { if (-not $j.Done -and -not $j.Failed) { $j.Status = if ($cancelled) { 'wartet (abgebrochen)' } else { 'wartet (pausiert)' } } }
Start-Sleep -Milliseconds 300
Get-ChildItem -LiteralPath $Temp -File -Force -ErrorAction SilentlyContinue | ForEach-Object { Remove-Quiet $_.FullName }
$S.TxtCopy = ''; $S.TxtEnc = ''; $S.TxtUp = ''
if ($S.TempoFile -and $S.Tempo.Count) { try { $S.Tempo | ConvertTo-Json | Set-Content -LiteralPath $S.TempoFile -Encoding UTF8 } catch {} }
if ($S.CountDone) { $all = $swAll.Elapsed.TotalSeconds; Log ('Dauer {0}. Ausgelastet: Holen {1:N0} %, GPU {2:N0} %, Hochladen {3:N0} %' -f (Fmt-Dur $all), (100 * $S.BusyCopy / $all), (100 * $S.BusyEnc / $all), (100 * $S.BusyUp / $all)) }

$completed = -not $cancelled -and -not $S.Pause
if ($cancelled) { Log 'Abgebrochen. Angefangene Dateien werden beim nächsten Start neu gemacht.' }
elseif ($S.Pause) { Log 'Pausiert. Mit "Start" geht es weiter.' }

if ($completed -and $S.DeleteList.Count -gt 0) {
    $n = 0
    foreach ($p in $S.DeleteList) { try { [IO.File]::Delete($p); $n++ } catch { Log "Konnte nicht löschen: $p" } }
    Log "$n ausgeschlossene Dateien von der Quelle gelöscht."
}

# Videos von der Quelle löschen: nur was geprüft im Ziel liegt
if ($completed -and $S.DeleteVerified) {
    $n = 0; $nb = 0.0; $kept = 0
    foreach ($job in $S.Jobs) {
        if ($S.Cancel) { break }
        $ok = $false
        try { $ok = if ($job.Verified) { $true } elseif ($job.Skipped) { Verify-Existing $job } else { $false } } catch { $ok = $false }
        if ($ok) {
            try { [IO.File]::Delete($job.Src); $n++; $nb += $job.Size; $job.Status = ($job.Status -replace '\s*\(geprüft\)$', '') + ', Quelle gelöscht' }
            catch { $kept++; Log "Konnte nicht löschen: $($job.Src)" }
        } else { $kept++; if (-not $job.Failed) { $job.Status = $job.Status + ', Quelle behalten (nicht geprüft)' } }
    }
    $S.TxtUp = ''
    Log ("{0} Videos ({1}) nach erfolgreicher Prüfung von der Quelle gelöscht, {2} behalten." -f $n, (GB $nb), $kept)
}
Log ("Fertig: {0} erledigt, {1} übersprungen, {2} Fehler. {3} -> {4}" -f $S.CountDone, $S.CountSkip, $S.CountFail, (GB $S.BytesDone), (GB $S.BytesOut))
[void][CamOffloadNative.Power]::SetThreadExecutionState([uint32]'0x80000000')
$S.Done = $true
