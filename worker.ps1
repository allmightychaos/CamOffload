# Arbeits-Teil der App: läuft im Hintergrund, spricht über $S (synchronisierte Hashtable) mit dem Fenster.
# Drei Stufen laufen gleichzeitig, jede in ihrem eigenen Thread:
#   Holen (Quelle -> lokal)  ->  Komprimieren (GPU, 2x parallel bei balanced/speed)  ->  Hochladen + Prüfen (lokal -> Ziel)
# Jede Kopie wird per SHA256 geprüft: beim Holen mitgerechnet, nach dem Hochladen vom Ziel zurückgelesen.
param($S)
$ErrorActionPreference = 'Stop'

# Native Helfer einmal pro Prozess kompilieren:
# - CamOffloadNative.Power: hält Windows während des Durchlaufs wach
# - CamOffloadIO: doppelt gepuffertes Kopieren/Prüfen (Lesen + SHA256 + Schreiben überlappt)
# - CamOffloadSched: Flow-Shop-Simulator und Reihenfolge-Optimierer für 1 oder 2 GPU-Slots
if (-not ('CamOffloadNative.Power' -as [type])) {
    Add-Type -Namespace CamOffloadNative -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);'
}
if (-not ('CamOffloadIO' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Threading.Tasks;

public static class CamOffloadIO {
    const int BUF = 4194304;
    static void Report(IDictionary state, string stage, string name, string what, long done, long total, Stopwatch sw) {
        if (sw.ElapsedMilliseconds < 500) return;
        sw.Restart();
        double pct = 100.0 * done / Math.Max(1.0, (double)total);
        state[stage] = string.Format("{0}\t{1}\t{2:N0} %\t{3:N2} / {4:N2} GB", name, what, pct, done / 1073741824.0, total / 1073741824.0);
    }
    static void CheckStop(IDictionary state, bool stopOnPause) {
        if (state == null) return;
        if (state["Cancel"] is bool && (bool)state["Cancel"]) throw new Exception("Abgebrochen");
        if (stopOnPause && state["Pause"] is bool && (bool)state["Pause"]) throw new Exception("PAUSE");
    }
    public static string CopyHash(string from, string to, IDictionary state, string stage, string name, string what, bool stopOnPause) {
        var b0 = new byte[BUF];
        var b1 = new byte[BUF];
        var sw = Stopwatch.StartNew();
        using (var sha = SHA256.Create())
        using (var src = new FileStream(from, FileMode.Open, FileAccess.Read, FileShare.Read, 4096, FileOptions.SequentialScan))
        using (var dst = new FileStream(to, FileMode.Create, FileAccess.Write, FileShare.None, 4096)) {
            long total = src.Length, done = 0;
            CheckStop(state, stopOnPause);
            int n = src.Read(b0, 0, BUF);
            byte[] cur = b0, nxt = b1;
            while (n > 0) {
                CheckStop(state, stopOnPause);
                var curBuf = cur; int curN = n; var nxtBuf = nxt;
                var readTask = Task.Run(() => src.Read(nxtBuf, 0, BUF));
                var hashTask = Task.Run(() => sha.TransformBlock(curBuf, 0, curN, null, 0));
                try {
                    dst.Write(curBuf, 0, curN);
                } catch {
                    try { Task.WaitAll(readTask, hashTask); } catch {}
                    throw;
                }
                Task.WaitAll(readTask, hashTask);
                done += curN;
                Report(state, stage, name, what, done, total, sw);
                n = readTask.Result;
                var tmp = cur; cur = nxt; nxt = tmp;
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            return BitConverter.ToString(sha.Hash).Replace("-", "");
        }
    }
    public static string HashFile(string path, bool noBuf, IDictionary state, string stage, string name, string what) {
        var b0 = new byte[BUF];
        var b1 = new byte[BUF];
        var sw = Stopwatch.StartNew();
        var opts = noBuf ? (FileOptions)0x20000000 : FileOptions.SequentialScan;
        using (var sha = SHA256.Create())
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, noBuf ? 1 : 4096, opts)) {
            long total = fs.Length, done = 0;
            CheckStop(state, false);
            int n = fs.Read(b0, 0, BUF);
            byte[] cur = b0, nxt = b1;
            while (n > 0) {
                CheckStop(state, false);
                var curBuf = cur; int curN = n; var nxtBuf = nxt;
                var readTask = Task.Run(() => fs.Read(nxtBuf, 0, BUF));
                try {
                    sha.TransformBlock(curBuf, 0, curN, null, 0);
                } catch {
                    try { readTask.Wait(); } catch {}
                    throw;
                }
                readTask.Wait();
                done += curN;
                Report(state, stage, name, what, done, total, sw);
                n = readTask.Result;
                var tmp = cur; cur = nxt; nxt = tmp;
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            return BitConverter.ToString(sha.Hash).Replace("-", "");
        }
    }
}
'@
}
if (-not ('CamOffloadSched' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;

public static class CamOffloadSched {
    struct Item { public int Id; public double Size, F, G, U; }

    static double Sim(Item[] ord, int maxEnc, double sharedFac) {
        int n = ord.Length;
        double t = 0; int nextF = 0, done = 0;
        bool upEver = false;
        var encQ = new Queue<int>();
        var upQ = new Queue<int>();
        int fBusy = -1, uBusy = -1;
        double fEnd = double.PositiveInfinity, uEnd = double.PositiveInfinity;
        int[] gSlot = new int[maxEnc];
        double[] gRem = new double[maxEnc];
        for (int i = 0; i < maxEnc; i++) gSlot[i] = -1;

        while (done < n) {
            if (uBusy == -1 && upQ.Count > 0) { uBusy = upQ.Dequeue(); uEnd = t + ord[uBusy].U; upEver = true; }
            int activeG = 0;
            for (int i = 0; i < maxEnc; i++) if (gSlot[i] != -1) activeG++;
            for (int i = 0; i < maxEnc; i++) {
                if (gSlot[i] == -1 && encQ.Count > 0) {
                    if (maxEnc > 1 && activeG == 1 && !upEver && n > 1) {
                        int other = (gSlot[0] != -1) ? gSlot[0] : gSlot[1];
                        if (ord[other].Size < 1536.0) break;
                    }
                    gSlot[i] = encQ.Dequeue(); gRem[i] = ord[gSlot[i]].G; activeG++;
                }
            }
            if (fBusy == -1 && nextF < n) {
                // gpuMBs ist der kombinierte Vollast-Durchsatz; bei 1 aktivem Slot von 2 ist er 1/sharedFac.
                double singleRel = (maxEnc > 1) ? (1.0 / sharedFac) : 1.0;
                double rateNow = (activeG > 1) ? 1.0 : singleRel;
                double runway = 0;
                for (int i = 0; i < maxEnc; i++) if (gSlot[i] != -1) runway += gRem[i] / rateNow;
                foreach (var q in encQ) runway += ord[q].G;
                double needF = ord[nextF].F;
                bool needNow = (encQ.Count < maxEnc) || (runway < needF * 1.35 + 15.0);
                bool softOk = (encQ.Count < maxEnc + 1) && (upQ.Count < 6);
                if ((needNow && encQ.Count < 8) || softOk) { fBusy = nextF++; fEnd = t + needF; }
            }
            double singleSlotRate = (maxEnc > 1) ? (1.0 / sharedFac) : 1.0;
            double ratePerSlot = (activeG > 1) ? (1.0 / activeG) : singleSlotRate;
            double nextT = Math.Min(fEnd, uEnd);
            for (int i = 0; i < maxEnc; i++) {
                if (gSlot[i] != -1) {
                    double ge = t + gRem[i] / ratePerSlot;
                    if (ge < nextT) nextT = ge;
                }
            }
            double dt = nextT - t;
            for (int i = 0; i < maxEnc; i++) if (gSlot[i] != -1) gRem[i] -= dt * ratePerSlot;
            t = nextT;
            if (fEnd <= t + 1e-9) { encQ.Enqueue(fBusy); fBusy = -1; fEnd = double.PositiveInfinity; }
            for (int i = 0; i < maxEnc; i++) {
                if (gSlot[i] != -1 && gRem[i] <= 1e-7) { upQ.Enqueue(gSlot[i]); gSlot[i] = -1; gRem[i] = 0; }
            }
            if (uEnd <= t + 1e-9) { done++; uBusy = -1; uEnd = double.PositiveInfinity; }
        }
        return t;
    }

    public static int[] Optimize(double[] sizesMB, double readMBs, double gpuMBs, double destMBs, bool backup, int maxEnc, double sharedFac) {
        int n = sizesMB.Length;
        var orig = new Item[n];
        double outFac = backup ? 1.7 : 0.7;
        for (int i = 0; i < n; i++) {
            double mb = sizesMB[i];
            orig[i] = new Item { Id = i, Size = mb, F = mb / readMBs, G = mb / gpuMBs, U = (mb * outFac) / destMBs };
        }
        if (n < 2) { var r = new int[n]; for (int i = 0; i < n; i++) r[i] = i; return r; }

        var cands = new List<Item[]>();
        cands.Add(orig);

        var asc = (Item[])orig.Clone();
        Array.Sort(asc, (a, b) => a.Size.CompareTo(b.Size));
        cands.Add(asc);

        var desc = (Item[])asc.Clone();
        Array.Reverse(desc);
        cands.Add(desc);

        // Gewichtete Pyramide (kleine Clips an beide Enden proportional zu Holen/Upload)
        var pyrW = new Item[n];
        int l = 0, r2 = n - 1; double sumL = 0, sumR = 0;
        for (int i = 0; i < n; i++) {
            var it = asc[i];
            if ((i == 0 && it.F <= it.U) || (i > 0 && sumL + it.F <= sumR + it.U)) { pyrW[l++] = it; sumL += it.F; }
            else { pyrW[r2--] = it; sumR += it.U; }
        }
        cands.Add(pyrW);

        // Alternierende Pyramide
        var pyrA = new Item[n]; l = 0; r2 = n - 1;
        for (int i = 0; i < n; i++) { if (i % 2 == 0) pyrA[l++] = asc[i]; else pyrA[r2--] = asc[i]; }
        cands.Add(pyrA);

        // Ramp-Up + LPT + Small-Tail: kleinste Clips ans Ende, sonst größten Clip der ohne GPU-Pause geholt werden kann
        for (int tl = 0; tl <= Math.Min(3, n - 1); tl++) {
            var pool = new List<Item>(n - tl);
            var tail = new List<Item>(tl);
            for (int i = 0; i < tl; i++) tail.Add(asc[i]);
            for (int i = tl; i < n; i++) pool.Add(asc[i]);
            var seq = new List<Item>(n);
            double fClk = 0, gClk = 0;
            while (pool.Count > 0) {
                double lead = Math.Max(0, gClk - fClk);
                int pick = -1;
                for (int i = pool.Count - 1; i >= 0; i--) { if (pool[i].F <= lead) { pick = i; break; } }
                if (pick == -1) pick = 0;
                var x = pool[pick]; pool.RemoveAt(pick); seq.Add(x);
                fClk += x.F; gClk = Math.Max(gClk, fClk) + x.G;
            }
            for (int i = tail.Count - 1; i >= 0; i--) seq.Add(tail[i]);
            cands.Add(seq.ToArray());
        }

        // Head-LPT-Tail für schnelle SD + 2x GPU
        for (int h = 1; h <= Math.Min(2, n / 2); h++) {
            for (int tl = 1; tl <= Math.Min(2, n - h); tl++) {
                var hlt = new Item[n]; int idx = 0;
                var hl = new List<Item>(); var tll = new List<Item>();
                for (int i = 0; i < h + tl; i++) {
                    if ((i % 2 == 0 && hl.Count < h) || tll.Count >= tl) hl.Add(asc[i]); else tll.Add(asc[i]);
                }
                foreach (var x in hl) hlt[idx++] = x;
                for (int i = n - 1; i >= h + tl; i--) hlt[idx++] = asc[i];
                for (int i = tll.Count - 1; i >= 0; i--) hlt[idx++] = tll[i];
                cands.Add(hlt);
            }
        }

        Item[] best = orig;
        double origT = Sim(orig, maxEnc, sharedFac);
        double bestT = origT;
        for (int c = 1; c < cands.Count; c++) {
            double v = Sim(cands[c], maxEnc, sharedFac);
            if (v < bestT - 1.0) { bestT = v; best = cands[c]; }
        }

        // Feinschliff per 2-opt (bei <= 80 Clips in wenigen Millisekunden)
        if (n <= 80) {
            var cur = (Item[])best.Clone();
            double curT = bestT;
            for (int pass = 0; pass < 3; pass++) {
                bool imp = false;
                for (int i = 0; i < n; i++) {
                    for (int j = i + 1; j < n; j++) {
                        var tmp = cur[i]; cur[i] = cur[j]; cur[j] = tmp;
                        double v = Sim(cur, maxEnc, sharedFac);
                        if (v < curT - 0.5) { curT = v; imp = true; }
                        else { tmp = cur[i]; cur[i] = cur[j]; cur[j] = tmp; }
                    }
                }
                if (!imp) break;
            }
            if (curT < bestT - 0.5) { bestT = curT; best = cur; }
        }

        // Originalreihenfolge behalten, wenn der Gewinn vernachlässigbar ist (< 2 s)
        if (origT - bestT < 2.0) best = orig;
        var res = new int[n];
        for (int i = 0; i < n; i++) res[i] = best[i].Id;
        return res;
    }
}
'@
}

$common = @'
$ErrorActionPreference = 'Stop'
$Inv  = [Globalization.CultureInfo]::InvariantCulture
$Temp = $S.TempDir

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

# Kopiert doppelt gepuffert (Lesen + SHA256 + Schreiben überlappt).
# Schreibt erst "<ziel>.part" und benennt erst nach Größenprüfung um. Gibt den Hash zurück.
function Copy-WithProgress($from, $to, $stage, $job, $what, [bool]$stopOnPause = $false) {
    $part = "$to.part"
    try {
        $h = [CamOffloadIO]::CopyHash($from, $part, $S, $stage, $job.Name, $what, $stopOnPause)
    } catch {
        Remove-Quiet $part
        $msg = $_.Exception.Message
        if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        throw $msg
    }
    if (([IO.FileInfo]$part).Length -ne ([IO.FileInfo]$from).Length) { Remove-Quiet $part; throw "Kopie unvollständig: $to" }
    if ([IO.File]::Exists($to)) { [IO.File]::Delete($to) }
    [IO.File]::Move($part, $to)
    $S[$stage] = ''
    $h
}

# SHA256 einer Datei. Am Ziel ungepuffert gelesen, damit wirklich vom Datenträger/NAS gelesen wird und nicht aus dem Cache.
function Hash-File($p, $stage, $job, $what) {
    foreach ($nobuf in @($true, $false)) {
        try {
            $h = [CamOffloadIO]::HashFile($p, $nobuf, $S, $stage, $job.Name, $what)
            $S[$stage] = ''
            return $h
        } catch {
            $msg = $_.Exception.Message
            if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
            if ($S.Cancel -or $msg -eq 'Abgebrochen' -or -not $nobuf) { throw $msg }      # ungepuffert nicht möglich -> normal lesen
        }
    }
}

function Fail($job, $err) {
    if ($S.Cancel) { throw $err }
    $msg = if ($err -is [Management.Automation.ErrorRecord]) { $err.Exception.Message } else { [string]$err }
    $job.Failed = $true; $job.Status = 'FEHLER: ' + $msg
    Log "FEHLER bei $($job.Name): $msg"
    Remove-Quiet $job.Out; Remove-Quiet $job.Local
    $consec = 0; $doPause = $false; $reason = ''
    $rootGone = $false; $destGone = $false
    foreach ($p in @($job.Src, $Temp)) {
        if (-not $p) { continue }
        $r = [IO.Path]::GetPathRoot($p)
        if ($r -and -not (Test-Path -LiteralPath $r -ErrorAction SilentlyContinue)) { $rootGone = $true; break }
    }
    $dstPaths = @()
    if ($job.OnlyBackup -or $S.Backup) { $dstPaths += $S.BackupDir }
    if (-not $job.OnlyBackup) { $dstPaths += $S.CompDir }
    foreach ($p in $dstPaths) {
        if (-not $p) { continue }
        $r = [IO.Path]::GetPathRoot($p)
        if ($r -and -not (Test-Path -LiteralPath $r -ErrorAction SilentlyContinue)) { $destGone = $true; $rootGone = $true; break }
    }
    [Threading.Monitor]::Enter($S.SyncRoot)
    try {
        $S['CountFail'] += 1
        $S['ConsecFail'] += 1
        $consec = $S['ConsecFail']
        if ($destGone) { $S['DestGone'] = $true }
        if (-not $S['Pause'] -and ($rootGone -or $consec -ge 2)) {
            $S['Pause'] = $true
            $doPause = $true
            $reason = if ($destGone) { 'Ziellaufwerk nicht mehr erreichbar' } elseif ($rootGone) { 'Laufwerk/Pfad nicht mehr erreichbar' } else { "$consec Fehler in Folge" }
        }
    } finally { [Threading.Monitor]::Exit($S.SyncRoot) }
    if ($doPause) { Log "Auto-Pause: $reason. Laufende Vorgänge werden sauber beendet." }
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
    $key = 'holen ' + [IO.Path]::GetPathRoot($job.Src)
    Add-Speed $key $job.Size $sw.Elapsed.TotalSeconds
    $S.ReadSpeed = Speed $key $S.ReadSpeed
    Add-Stat 'BusyCopy' $sw.Elapsed.TotalSeconds
}
# Passt die Datei (und ihr Encode) noch auf die lokale Platte? Ist dort nichts von uns, wird es immer versucht.
function Has-Room($job) {
    $mine = @($S.Work | Where-Object { $_.InTemp -and -not $_.Done -and -not $_.Failed })
    if (-not $mine) { return $true }
    try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($Temp))).AvailableFreeSpace } catch { return $true }
    foreach ($m in $mine) {
        if ($m.NeedOut) {
            $written = 0L
            if ($m.Out -and [IO.File]::Exists($m.Out)) { try { $written = ([IO.FileInfo]$m.Out).Length } catch {} }
            $free -= [math]::Max(0L, ($m.Size - $written))
        }
    }
    ($free - $job.Size * $(if ($job.OnlyBackup) { 1 } else { 2 })) -gt 5GB
}
# Zeitbasierter Vorlauf: GPU nie aushungern (auch nicht, wenn mehrere kleine Clips im Upload warten).
# Dazwischen werden "nur sichern"-Dateien eingeschoben, solange die GPU sicher versorgt ist.
function Next-Job($toEnc, $toBk) {
    $q = $S.EncQ.Count; $up = $S.UpQ.Count; $maxEnc = [int]$S.MaxEnc
    $read = [math]::Max(1.0, [double]$S.ReadSpeed) * 1MB
    $gpu  = [math]::Max(1.0, [double]$S.GpuSpeed) * 1MB
    $runway = [double]$S.EncLeft
    foreach ($x in $S.EncQ.ToArray()) { $runway += $x.Size / $gpu }

    # 1. GPU hat Vorrang: direkt holen, wenn Slots/Puffer knapp sind oder der nächste Clip sonst nicht rechtzeitig ankommt
    if ($toEnc.Count -gt 0) {
        $needNext = $toEnc[0].Size / $read
        if ($q -lt $maxEnc -or ($q -lt 8 -and $runway -lt ($needNext * 1.35 + 15.0))) { return $toEnc[0] }
    }
    # 2. "Nur sichern"-Clips einschieben, wenn sie in den GPU-Vorlauf passen (oder keine Encodes mehr offen sind)
    if ($toBk.Count -gt 0 -and $up -lt 4) {
        if ($toEnc.Count -eq 0) { return $toBk[0] }
        $fit = $toBk | Where-Object { ($_.Size + $toEnc[0].Size) / $read + 5.0 -le $runway } | Sort-Object { $_.Size } -Descending | Select-Object -First 1
        if ($fit) { return $fit }
        if ($q -ge $maxEnc + 1) { return ($toBk | Sort-Object { $_.Size } | Select-Object -First 1) }
    }
    # 3. Sanfter Vorlauf, solange SSD und Upload-Schlange entspannt sind
    if ($toEnc.Count -gt 0 -and $q -lt ($maxEnc + 1) -and $up -lt 6) { return $toEnc[0] }
    $null
}
try {
    $toEnc = New-Object Collections.ArrayList; $toBk = New-Object Collections.ArrayList
    foreach ($job in $S.Work) { if ($job.OnlyBackup) { [void]$toBk.Add($job) } else { [void]$toEnc.Add($job) } }
    while ($toEnc.Count + $toBk.Count -gt 0) {
        if ($S.Cancel -or $S.EncDone) { return }
        $job = if ($S.Pause) { $null } else { Next-Job $toEnc $toBk }
        if (-not $job -or -not (Has-Room $job)) { Start-Sleep -Milliseconds 200; continue }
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
    $S.UpStarted = $true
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
    [Threading.Monitor]::Enter($S.SyncRoot); try { $S['ConsecFail'] = 0 } finally { [Threading.Monitor]::Exit($S.SyncRoot) }
    Log ('{0}: {1}, {2} -> {3} in {4}, Prüfsumme ok' -f $job.Name, $how, (GB $job.Size), (GB $job.OutBytes), (Fmt-Dur ((Get-Date) - $job.T0).TotalSeconds))
}
try {
    while ($true) {
        if ($S.Cancel -or $S.DestGone) { return }
        $job = $null
        if ($S.UpQ.TryDequeue([ref]$job)) { try { Finish $job } catch { Fail $job $_ } }
        elseif ($S.EncDone -and $S.FetchDone -and $S.UpQ.IsEmpty) { return }
        else { Start-Sleep -Milliseconds 150 }
    }
} catch {} finally { $S.TxtUp = '' }
'@

. ([ScriptBlock]::Create($common))

# ---------------- Stufe 2: Komprimieren (dieser Thread, 1 oder 2 parallele Encodes) ----------------
$script:encs  = New-Object Collections.ArrayList
$script:swPol = [Diagnostics.Stopwatch]::StartNew()
$script:swGpu = [Diagnostics.Stopwatch]::StartNew()

function Account-Gpu {
    $dt = $script:swGpu.Elapsed.TotalSeconds
    $script:swGpu.Restart()
    $cnt = $script:encs.Count
    if ($cnt -gt 0 -and $dt -gt 0) {
        Add-Stat 'BusyEnc' $dt
        $share = $dt / $cnt
        foreach ($e in $script:encs) { $e.GpuSec += $share }
    }
}

function Poll-Encodes {
    if ($script:encs.Count -eq 0) { $S.TxtEnc = ''; $S.EncLeft = 0.0; return }
    if ($script:swPol.ElapsedMilliseconds -lt 600) { return }
    $script:swPol.Restart()
    $gpuBps = [math]::Max(1.0, [double]$S.GpuSpeed) * 1MB
    $sumSp = 0.0; $remWork = 0.0; $shown = @()
    foreach ($e in $script:encs) {
        try {   # nur Anzeige: darf nie die eigentliche Arbeit abbrechen
            if (Test-Path -LiteralPath $e.Prog) {
                $pl = @(Get-Content -LiteralPath $e.Prog -Tail 12 -ErrorAction SilentlyContinue)
                $us = ([string]($pl | Where-Object { $_ -like 'out_time_us=*' } | Select-Object -Last 1)) -replace 'out_time_us=', ''
                $sp = ToD ((([string]($pl | Where-Object { $_ -like 'speed=*' } | Select-Object -Last 1)) -replace 'speed=', '' -replace 'x', '').Trim())
                if ($us -match '^\d+$' -and $e.Dur -gt 0) {
                    $pos = [double]$us / 1e6; $pct = [math]::Min(100, 100 * $pos / $e.Dur)
                    $e.Pct = $pct; $e.Sp = $sp
                    $e.Eta = if ($sp -gt 0) { ($e.Dur - $pos) / $sp } else { $e.Job.Size * (1.0 - $pct / 100.0) / $gpuBps }
                    $e.Job.Status = 'wird komprimiert {0:N0} %' -f $pct
                }
            }
        } catch {}
        $sumSp += $e.Sp
        $remWork += [math]::Max(0.0, $e.Job.Size * (1.0 - $e.Pct / 100.0)) / $gpuBps
        $shown += $e
    }
    $S.EncLeft = $remWork
    if ($shown.Count -eq 1) {
        $e = $shown[0]
        $S.TxtEnc = "{0}`t{1:N2}x`t{2:N0} %`tnoch {3}" -f $e.Job.Name, $e.Sp, $e.Pct, (Fmt-Dur $e.Eta)
    } else {
        $a = $shown[0]; $b = $shown[1]
        $S.TxtEnc = "{0} (+1)`t{1:N2}x (2x)`t{2:N0} %`tnoch {3}  ({4} {5:N0} %)" -f $a.Job.Name, $sumSp, $a.Pct, (Fmt-Dur $a.Eta), $b.Job.Name, $b.Pct
    }
}

# Startet einen Encode-Job. Gibt $true zurück, wenn ein ffmpeg-Prozess gestartet wurde; $false bei 1:1-Kopie (sofort uploadbereit).
function Start-Work($job) {
    $job.Result = $job.Local; $job.Mode = 'kopiert'; $job.Grund = ''
    $encode = $false; $dur = 0; $srcFrames = 0
    try {
        # nb_frames direkt hier mitlesen -> spart einen separaten ffprobe-Aufruf nach dem Encode
        $j = ((& ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,r_frame_rate,nb_frames -show_entries format=duration,bit_rate:format_tags=encoder -of json $job.Local) -join '') | ConvertFrom-Json
        $vs = $j.streams[0]; $fps = 0
        if ($vs.r_frame_rate) { $p = $vs.r_frame_rate -split '/'; if ((ToD $p[1]) -gt 0) { $fps = (ToD $p[0]) / (ToD $p[1]) } }
        if ([string]$vs.nb_frames -match '\d+') { $srcFrames = [int]$matches[0] }
        $mbps = (ToD $j.format.bit_rate) / 1e6; $dur = ToD $j.format.duration
        $isCam = ([string]$j.format.tags.encoder) -like 'DJI*'
        $encode = $isCam -and $mbps -ge $S.MinMbps -and $vs.codec_name -in @('hevc', 'h264') -and $fps -gt 0 -and $dur -gt 0
        if (-not $encode) { $job.Grund = if (-not $isCam) { 'kein Kamera-Original' } elseif ($mbps -lt $S.MinMbps) { 'niedrige Bitrate' } else { 'Format' } }
    } catch { $job.Grund = 'kein Video' }
    if (-not $encode) { return $false }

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
    $gpuBps = [math]::Max(1.0, [double]$S.GpuSpeed) * 1MB
    $e = @{ Proc = $proc; Job = $job; Prog = $prog; Dur = $dur; SrcFrames = $srcFrames; GpuSec = 0.0; Pct = 0.0; Sp = 0.0; Eta = ($job.Size / $gpuBps) }
    Account-Gpu
    [void]$script:encs.Add($e)
    $job.Status = 'wird komprimiert 0 %'
    $true
}

function Complete-Work($e) {
    $job = $e.Job
    $e.Proc.WaitForExit()
    Remove-Quiet $e.Prog
    if ($e.Proc.ExitCode -ne 0) { throw "ffmpeg Exitcode $($e.Proc.ExitCode) (Log in logs\)" }
    $fi = if ($e.SrcFrames -gt 0) { $e.SrcFrames } else { Frames $job.Local }
    $fo = Frames $job.Out
    $ok = if ($fi -gt 0 -and $fo -gt 0) { $fi -eq $fo } else { [math]::Abs((Dur $job.Out) - $e.Dur) -lt 0.1 }
    if (-not $ok) { throw "Frame-Anzahl stimmt nicht ($fo statt $fi)" }
    $gpuKey = 'gpu ' + $S.Preset
    Add-Speed $gpuKey $job.Size ([math]::Max(0.1, $e.GpuSec))
    $S.GpuSpeed = Speed $gpuKey $S.GpuSpeed
    if (([IO.FileInfo]$job.Out).Length -lt $job.Size) {
        $job.Result = $job.Out; $job.Mode = 'komprimiert'
        if (-not $S.Backup) { Remove-Quiet $job.Local }   # Platz schaffen, hochgeladen wird nur der Encode
    } else {
        $job.Grund = 'Encode nicht kleiner'; Remove-Quiet $job.Out
    }
    $job.NeedOut = $false
    $job.Status = 'wartet auf Upload'
    $S.UpStarted = $true
    $S.UpQ.Enqueue($job)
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

# Bringt die Videos zum Komprimieren per Simulator + 2-opt in die schnellste Reihenfolge (Pyramide / Ramp-LPT-Tail / auf-/absteigend).
function Sort-Work($jobs, $read, $gpu, $dest, $maxEnc, $sharedFac) {
    if ($jobs.Count -lt 2) { return $jobs }
    $sizes = New-Object double[] $jobs.Count
    for ($i = 0; $i -lt $jobs.Count; $i++) { $sizes[$i] = [double]$jobs[$i].Size / 1MB }
    $idx = [CamOffloadSched]::Optimize($sizes, [double]$read, [double]$gpu, [double]$dest, [bool]$S.Backup, [int]$maxEnc, [double]$sharedFac)
    foreach ($k in $idx) { $jobs[$k] }
}

function New-Stage($code) {
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript("param(`$S)`n" + $common + "`n" + $code).AddArgument($S)
    @{ PS = $ps; H = $ps.BeginInvoke() }
}

# ---------------- Hauptablauf ----------------
[void][CamOffloadNative.Power]::SetThreadExecutionState([uint32]'0x80000001')   # PC bleibt wach, solange es läuft
New-Item -ItemType Directory -Force $Temp, $S.LogDir | Out-Null
Get-ChildItem -LiteralPath $Temp -File -Force | ForEach-Object { Remove-Quiet $_.FullName }

$work = New-Object Collections.ArrayList
foreach ($job in $S.Jobs) {
    $target = if ($job.OnlyBackup) { Join-Path $S.BackupDir $job.Name } else { Join-Path $S.CompDir $job.Name }
    if ([IO.File]::Exists($target)) { $job.Status = 'schon vorhanden, übersprungen'; $job.Done = $true; $job.Skipped = $true; $S.CountSkip++; $S.BytesDone += $job.Size; continue }
    $job.Status = 'wartet'; [void]$work.Add($job)
}
$S.Tempo = [hashtable]::Synchronized(@{}); $S.EncLeft = 0.0; $S.BusyCopy = 0.0; $S.BusyEnc = 0.0; $S.BusyUp = 0.0; $S.UpStarted = $false; $S.ConsecFail = 0; $S.DestGone = $false
if ($S.TempoFile -and (Test-Path -LiteralPath $S.TempoFile)) { try { (Get-Content -LiteralPath $S.TempoFile -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $S.Tempo[$_.Name] = [double]$_.Value } } catch {} }

# Bei balanced/speed skaliert AMF mit 2 parallelen Streams (~128 fps statt ~110 fps); quality bleibt bei 1 Stream (~61 fps).
$S.MaxEnc = if ($S.Preset -eq 'quality') { 1 } else { 2 }
$sharedFac = if ($S.Preset -eq 'speed') { 1.25 } elseif ($S.Preset -eq 'balanced') { 1.16 } else { 1.0 }
$defaultGpu = if ($S.Preset -eq 'quality') { 13.5 } elseif ($S.Preset -eq 'speed') { 29.0 } else { 26.5 }

# Startwerte gelten nur, bis der erste Durchlauf gemessen ist
$S.ReadSpeed = if ($work.Count) { Speed ('holen ' + [IO.Path]::GetPathRoot($work[0].Src)) 90 } else { 90 }
$S.GpuSpeed  = Speed ('gpu ' + $S.Preset) $defaultGpu
$destSpeed   = if ($S.CompDir) { Speed ('ziel ' + [IO.Path]::GetPathRoot($S.CompDir)) 30 } else { 30 }
$encList = @($work | Where-Object { -not $_.OnlyBackup })
$bkList  = @($work | Where-Object { $_.OnlyBackup })
$S.Work  = @(Sort-Work $encList $S.ReadSpeed $S.GpuSpeed $destSpeed $S.MaxEnc $sharedFac) + $bkList

$swAll = [Diagnostics.Stopwatch]::StartNew()
$S.EncQ = New-Object 'Collections.Concurrent.ConcurrentQueue[object]'
$S.UpQ  = New-Object 'Collections.Concurrent.ConcurrentQueue[object]'
$S.FetchDone = $false; $S.EncDone = $false
Log ("{0} Dateien zu bearbeiten ({1}), {2} schon vorhanden. QP {3}, Preset {4} ({5}x GPU)" -f $work.Count, (GB ($work | ForEach-Object { $_.Size } | Measure-Object -Sum).Sum), $S.CountSkip, $S.QP, $S.Preset, $S.MaxEnc)

$stages = @((New-Stage $fetchCode), (New-Stage $upCode))
$cancelled = $false
try {
    while ($true) {
        if ($S.Cancel) { throw 'Abgebrochen' }
        Account-Gpu

        # 1. Fertige Encodes einsammeln und direkt an Upload weitergeben
        for ($i = $script:encs.Count - 1; $i -ge 0; $i--) {
            $e = $script:encs[$i]
            if ($e.Proc.HasExited) {
                $script:encs.RemoveAt($i)
                try { Complete-Work $e } catch { Fail $e.Job $_ }
            }
        }

        # 2. Freie GPU-Slots aus EncQ nachfüllen (solange nicht pausiert)
        while (-not $S.Pause -and $script:encs.Count -lt $S.MaxEnc) {
            # Warm-Start: ganz am Anfang einen kleinen ersten Clip nicht ausbremsen, damit Upload sofort anläuft
            if ($S.MaxEnc -gt 1 -and $script:encs.Count -eq 1 -and -not $S.UpStarted -and $encList.Count -gt 1 -and $script:encs[0].Job.Size -lt 1.5GB) { break }
            $job = $null
            if (-not $S.EncQ.TryDequeue([ref]$job)) { break }
            if ($job.Failed) { continue }
            try {
                if (-not (Start-Work $job)) {
                    $job.NeedOut = $false; $job.Status = 'wartet auf Upload'; $S.UpStarted = $true; $S.UpQ.Enqueue($job)
                }
            } catch { Fail $job $_ }
        }

        # 3. Fortschritt aktualisieren oder sauber beenden
        Poll-Encodes
        if ($script:encs.Count -eq 0) {
            if ($S.Pause) { break }
            if ($S.FetchDone -and $S.EncQ.IsEmpty) { break }
        }
        Start-Sleep -Milliseconds 100
    }
} catch {
    $cancelled = $true; $S.Cancel = $true
} finally {
    Account-Gpu
    $S.EncDone = $true
    foreach ($e in @($script:encs)) { try { $e.Proc.Kill() } catch {}; Remove-Quiet $e.Prog; Remove-Quiet $e.Job.Out }
    $script:encs.Clear()
    $S.TxtEnc = ''; $S.EncLeft = 0.0
}

# auf Holen und Hochladen warten (Hochladen arbeitet seine Warteschlange noch ab)
while (@($stages | Where-Object { -not $_.H.IsCompleted }).Count -gt 0) { Start-Sleep -Milliseconds 150 }
foreach ($st in $stages) { foreach ($e in $st.PS.Streams.Error) { Log "FEHLER (intern): $e" }; $st.PS.Dispose() }

$left = $null
while ($S.EncQ.TryDequeue([ref]$left)) { Remove-Quiet $left.Local }
foreach ($j in $work) { if (-not $j.Done -and -not $j.Failed) { $j.Status = if ($cancelled) { 'wartet (abgebrochen)' } else { 'wartet (pausiert)' } } }
Start-Sleep -Milliseconds 200
Get-ChildItem -LiteralPath $Temp -File -Force -ErrorAction SilentlyContinue | ForEach-Object { Remove-Quiet $_.FullName }
$S.TxtCopy = ''; $S.TxtEnc = ''; $S.TxtUp = ''
if ($S.TempoFile -and $S.Tempo.Count) { try { $S.Tempo | ConvertTo-Json | Set-Content -LiteralPath $S.TempoFile -Encoding UTF8 } catch {} }
if ($S.CountDone) { $all = $swAll.Elapsed.TotalSeconds; Log ('Dauer {0}. Ausgelastet: Holen {1:N0} %, GPU {2:N0} %, Hochladen {3:N0} %' -f (Fmt-Dur $all), (100 * $S.BusyCopy / $all), (100 * $S.BusyEnc / $all), (100 * $S.BusyUp / $all)) }

$completed = -not $cancelled -and -not $S.Pause
if ($cancelled) { Log 'Abgebrochen. Angefangene Dateien werden beim nächsten Start neu gemacht.' }
elseif ($S.Pause) { Log 'Pausiert. Mit "Start" geht es weiter.' }

if ($completed -and $S.DeleteList.Count -gt 0) {
    if ($S.CountFail -eq 0) {
        $n = 0
        foreach ($p in $S.DeleteList) { try { [IO.File]::Delete($p); $n++ } catch { Log "Konnte nicht löschen: $p" } }
        Log "$n ausgeschlossene Dateien von der Quelle gelöscht."
    } else {
        Log "$($S.DeleteList.Count) ausgeschlossene Dateien behalten (Durchlauf hatte $($S.CountFail) Fehler)."
    }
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
