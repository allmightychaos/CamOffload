# CamOffload: Dateien von der Kamera auswählen, Originale auf den NAS sichern und komprimiert ablegen.
param([switch]$SelfTest, [string]$SelfTestFolder, [string]$SelfTestDesign)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

$App        = $PSScriptRoot
$CfgFile    = Join-Path $App 'einstellungen.json'
$BatchSrc   = 'D:\Videos\Camera'
$BatchDst   = 'D:\Videos\Camera (compressed)'
$BatchState = ''   # optional: JSONL-Liste eines separaten Stapel-Skripts, leer = aus
$TempDir    = Join-Path $App 'temp'   # Zwischendateien, am besten auf einer schnellen SSD
$LocalCfg   = Join-Path $App 'lokal.ps1'   # optional: eigene Werte für die Variablen oben, nicht in git
if (Test-Path -LiteralPath $LocalCfg) { . $LocalCfg }

$cfg = @{ quelle = ''; ausschliessen = '*.LRF'; loeschen = $false; origAuch = $false; quelleLoeschen = $false; sichernNach = $BatchSrc; kompNach = $BatchDst; qp = 33; preset = 'balanced'; design = 'System' }
if (Test-Path $CfgFile) { try { (Get-Content $CfgFile -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $cfg[$_.Name] = $_.Value } } catch {} }
if (-not $cfg.quelle -or -not (Test-Path -LiteralPath $cfg.quelle -ErrorAction SilentlyContinue)) {
    $cam = Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.FileSystemLabel -match 'OsmoAction|SD_Card|DJI' } | Select-Object -First 1
    if ($cam) { $cfg.quelle = "$($cam.DriveLetter):\" }
}

function Auto-Comp($s) {
    $s = $s.Trim().TrimEnd('\')
    $root = $BatchSrc.Trim().TrimEnd('\')
    $dst  = $BatchDst.Trim().TrimEnd('\')
    if ($root -and $dst -and $root -ine $dst -and ($s -ieq $root -or $s.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))) {
        return $dst + $s.Substring($root.Length)
    }
    $null
}

if (-not ('WinTheme' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinTheme {
    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
    [DllImport("uxtheme.dll", EntryPoint = "#135")]
    static extern int SetPreferredAppMode(int mode);
    [DllImport("uxtheme.dll", EntryPoint = "#136")]
    static extern void FlushMenuThemes();
    public static void ApplyTitleBar(IntPtr hwnd, bool dark, int captionBgr) {
        if (hwnd == IntPtr.Zero) return;
        int d = dark ? 1 : 0;
        DwmSetWindowAttribute(hwnd, 20, ref d, 4);
        DwmSetWindowAttribute(hwnd, 35, ref captionBgr, 4);
    }
    public static void SetAppMode(bool dark) {
        SetPreferredAppMode(dark ? 2 : 3);
        FlushMenuThemes();
    }
}
'@
}

if (-not ('CamRow' -as [type])) {
    Add-Type -TypeDefinition @'
using System.ComponentModel;
using System.IO;
public class CamRow : INotifyPropertyChanged {
    public event PropertyChangedEventHandler PropertyChanged;
    void Notify(string name) {
        var h = PropertyChanged;
        if (h != null) h(this, new PropertyChangedEventArgs(name));
    }
    public FileInfo File { get; set; }
    public string Name { get; set; }
    public string Folder { get; set; }
    public string SizeText { get; set; }
    bool _checked;
    public bool Checked {
        get { return _checked; }
        set { if (_checked == value) return; _checked = value; Notify("Checked"); Notify("Action"); }
    }
    bool _excluded;
    public bool Excluded {
        get { return _excluded; }
        set { if (_excluded == value) return; _excluded = value; Notify("Excluded"); }
    }
    bool _onlyBackup;
    public bool OnlyBackup {
        get { return _onlyBackup; }
        set { if (_onlyBackup == value) return; _onlyBackup = value; Notify("OnlyBackup"); Notify("Action"); }
    }
    string _status = "";
    public string Status {
        get { return _status; }
        set { if (_status == value) return; _status = value; Notify("Status"); }
    }
    public string Action {
        get { return !_checked ? "\u2013" : (_onlyBackup ? "nur sichern" : "komprimieren"); }
    }
}
'@
}

$wpfApp = [Windows.Application]::Current
if (-not $wpfApp) { $wpfApp = New-Object Windows.Application; $wpfApp.ShutdownMode = 'OnExplicitShutdown' }
$stylesDict = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $App 'ui\styles.xaml')))
[void]$wpfApp.Resources.MergedDictionaries.Add($stylesDict)

$script:themeDict = $null; $script:isDark = $false; $script:bgHex = 'F3F3F3'
function Apply-TitleBar($win) {
    if (-not $win) { return }
    try {
        $h = (New-Object Windows.Interop.WindowInteropHelper $win).Handle
        if ($h -ne [IntPtr]::Zero) {
            $bgr = [Convert]::ToInt32($script:bgHex.Substring(4, 2) + $script:bgHex.Substring(2, 2) + $script:bgHex.Substring(0, 2), 16)
            [WinTheme]::ApplyTitleBar($h, $script:isDark, $bgr)
        }
    } catch {}
}
function Set-Theme($design) {
    $dark = switch ($design) {
        'Dunkel' { $true }
        'Hell'   { $false }
        default  {
            try { (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0 }
            catch { $false }
        }
    }
    $pal = if ($dark) {
        @{ Bg = '202020'; Card = '2B2B2B'; CardLine = '3A3A3A'; RowAlt = '313131'; Text = 'FFFFFF'; Text2 = 'C5C5C5'; TextOff = '7A7A7A'; Ctl = '373737'; CtlOff = '2D2D2D'; CtlLine = '4A4A4A'; Hover = '383838'; Select = '424242'; Menu = '2C2C2C'; Accent = '4CC2FF'; AccentText = '000000' }
    } else {
        @{ Bg = 'F3F3F3'; Card = 'FBFBFB'; CardLine = 'E5E5E5'; RowAlt = 'F2F2F2'; Text = '1B1B1B'; Text2 = '5D5D5D'; TextOff = '9D9D9D'; Ctl = 'FFFFFF'; CtlOff = 'F5F5F5'; CtlLine = 'CFCFCF'; Hover = 'EAEAEA'; Select = 'DCEAF8'; Menu = 'FFFFFF'; Accent = '005FB8'; AccentText = 'FFFFFF' }
    }
    $brushes = ($pal.GetEnumerator() | ForEach-Object { '<SolidColorBrush x:Key="{0}" Color="#{1}"/>' -f $_.Key, $_.Value }) -join ''
    $dict = [Windows.Markup.XamlReader]::Parse('<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">' + $brushes + '</ResourceDictionary>')
    if ($script:themeDict) { [void]$wpfApp.Resources.MergedDictionaries.Remove($script:themeDict) }
    [void]$wpfApp.Resources.MergedDictionaries.Add($dict)
    $script:themeDict = $dict; $script:isDark = $dark; $script:bgHex = $pal.Bg
    try { [WinTheme]::SetAppMode($dark) } catch {}
    if ($script:form) { Apply-TitleBar $script:form }
}

$initDesign = if ($SelfTest -and $SelfTestDesign) { $SelfTestDesign } else { [string]$cfg.design }
if ($initDesign -notin @('System', 'Hell', 'Dunkel')) { $initDesign = 'System' }
Set-Theme $initDesign

$xaml = [IO.File]::ReadAllText((Join-Path $App 'ui\window.xaml'))
$form = [Windows.Markup.XamlReader]::Parse($xaml)
foreach ($m in [regex]::Matches($xaml, 'x:Name="([^"]+)"')) { Set-Variable $m.Groups[1].Value ($form.FindName($m.Groups[1].Value)) }
try { $form.Icon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri (Join-Path $App 'CamOffload.ico'))) } catch {}
$form.Add_SourceInitialized({ Apply-TitleBar $form })

# Steuerelemente mit gespeicherten Werten füllen
foreach ($x in @('System', 'Hell', 'Dunkel')) { [void]$cbTheme.Items.Add($x) }
$cbTheme.SelectedItem = $initDesign
$cbTheme.Add_SelectionChanged({
    if ($cbTheme.SelectedItem) {
        $cfg.design = [string]$cbTheme.SelectedItem
        Set-Theme $cfg.design
    }
})

$tbEx.Text = [string]$cfg.ausschliessen
$cbDel.IsChecked = [bool]$cfg.loeschen
$tbBk.Text = [string]$cfg.sichernNach
$tbComp.Text = [string]$cfg.kompNach
$cbKeep.IsChecked = [bool]$cfg.origAuch
$cbDelSrc.IsChecked = [bool]$cfg.quelleLoeschen

foreach ($q in 20..45) { [void]$cbQP.Items.Add($q) }
$qpVal = [int]$cfg.qp; if ($qpVal -lt 20 -or $qpVal -gt 45) { $qpVal = 33 }
$cbQP.SelectedItem = $qpVal
foreach ($p in @('quality', 'balanced', 'speed')) { [void]$cbPreset.Items.Add($p) }
$cbPreset.SelectedItem = [string]$cfg.preset

# Fortschritts-Zeilen in gridProg (3 Zeilen x 5 Spalten: Schritt, Datei, Tätigkeit/Tempo, %, Menge/Restzeit)
$progRows = @{}
$stageSpecs = @(
    @{ Key = 'Copy'; Label = 'Holen';        Row = 0 }
    @{ Key = 'Enc';  Label = 'Komprimieren'; Row = 1 }
    @{ Key = 'Up';   Label = 'Hochladen';    Row = 2 }
)
foreach ($st in $stageSpecs) {
    $cells = @()
    for ($c = 0; $c -lt 5; $c++) {
        $tb = New-Object Windows.Controls.TextBlock
        $tb.VerticalAlignment = 'Center'
        [Windows.Controls.Grid]::SetRow($tb, $st.Row)
        [Windows.Controls.Grid]::SetColumn($tb, $c)
        if ($c -eq 0) {
            $tb.Text = $st.Label
            $tb.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'Text2')
        } else {
            $tb.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'Text')
            if ($c -eq 1) { $tb.TextTrimming = 'CharacterEllipsis'; $tb.Margin = New-Object Windows.Thickness(0, 0, 12, 0) }
            elseif ($c -eq 3) { $tb.HorizontalAlignment = 'Right' }
            elseif ($c -eq 4) { $tb.Margin = New-Object Windows.Thickness(24, 0, 0, 0) }
        }
        [void]$gridProg.Children.Add($tb)
        $cells += $tb
    }
    $progRows[$st.Key] = $cells
}
function Set-Progress($key, $val) {
    $cells = $progRows[$key]
    if ([string]::IsNullOrEmpty($val)) {
        $cells[0].FontWeight = [Windows.FontWeights]::Normal
        $cells[0].SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'Text2')
        for ($i = 1; $i -lt 5; $i++) { $cells[$i].Text = '' }
    } else {
        $parts = $val -split "`t", 4
        $cells[0].FontWeight = [Windows.FontWeights]::Bold
        $cells[0].SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'Text')
        for ($i = 0; $i -lt 4; $i++) { $cells[$i + 1].Text = if ($i -lt $parts.Count) { $parts[$i] } else { '' } }
    }
}

$rows = New-Object 'Collections.ObjectModel.ObservableCollection[CamRow]'
$lv.ItemsSource = $rows
$lv.Tag = $true

$script:running = $false; $script:bulk = $false; $script:lastAuto = Auto-Comp $tbBk.Text

function Do-Events {
    $frame = New-Object Windows.Threading.DispatcherFrame
    [void][Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke(
        [Windows.Threading.DispatcherPriority]::ContextIdle,
        [Windows.Threading.DispatcherOperationCallback]{ param($f) $f.Continue = $false; $null },
        $frame
    )
    [Windows.Threading.Dispatcher]::PushFrame($frame)
}
function Update-Summary {
    if ($script:bulk) { return }
    foreach ($r in $rows) { Show-Action $r }
    $sel = @($rows | Where-Object { $_.Checked }); $ex = @($rows | Where-Object { $_.Excluded })
    $selGB = ($sel | ForEach-Object { $_.File.Length } | Measure-Object -Sum).Sum / 1GB
    $exGB  = ($ex | ForEach-Object { $_.File.Length } | Measure-Object -Sum).Sum / 1GB
    $lblSum.Text = '{0} ausgewählt ({1:N1} GB)   |   {2} ausgeschlossen ({3:N2} GB)   |   {4} Dateien insgesamt' -f $sel.Count, $selGB, $ex.Count, $exGB, $rows.Count
}
function Show-Action($row) {
    if (-not $row) { return }
    if ($row.Excluded -and -not $script:running) { $row.Status = $(if ($row.Checked) { '' } else { 'ausgeschlossen' }) }
}
function Set-Action($row, $onlyBackup) { $row.OnlyBackup = $onlyBackup; if (-not $row.Checked) { $row.Checked = $true }; Show-Action $row; Update-Summary }
function Apply-Exclude {
    $pats = @($tbEx.Text -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $script:bulk = $true
    foreach ($r in $rows) {
        $m = $false; foreach ($p in $pats) { if ($r.File.Name -like $p) { $m = $true; break } }
        if ($r.Excluded -ne $m) {
            $r.Excluded = $m; $r.Checked = -not $m
            $r.Status = $(if ($m) { 'ausgeschlossen' } else { '' })
        }
    }
    $script:bulk = $false; Update-Summary
}
function Load-Files($files, $base) {
    $script:bulk = $true; $rows.Clear()
    foreach ($f in ($files | Sort-Object FullName)) {
        $rel = if ($base) { $f.DirectoryName.Substring($base.TrimEnd('\').Length).TrimStart('\') } else { $f.DirectoryName }
        $r = New-Object CamRow
        $r.File = $f; $r.Name = $f.Name; $r.Folder = $rel; $r.SizeText = ('{0:N2} GB' -f ($f.Length / 1GB))
        $r.Checked = $true; $r.Excluded = $false; $r.OnlyBackup = $false; $r.Status = ''
        $rows.Add($r)
    }
    $script:bulk = $false; Apply-Exclude
}

# Explorer-Dialog zur Ordnerwahl. Der alte FolderBrowserDialog lädt seinen Baum ständig neu und verwirft dabei Eingaben.
$FolderDialogCode = @'
using System;
using System.Runtime.InteropServices;
public static class FolderDialog {
    [ComImport, Guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7")] class Dlg { }
    [ComImport, Guid("42F85136-DB7E-439C-85F1-E4075D135FC8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFileDialog {
        [PreserveSig] int Show(IntPtr owner);
        void SetFileTypes(uint n, IntPtr types); void SetFileTypeIndex(uint i); void GetFileTypeIndex(out uint i);
        void Advise(IntPtr events, out uint cookie); void Unadvise(uint cookie);
        void SetOptions(uint o); void GetOptions(out uint o);
        void SetDefaultFolder(IShellItem i); void SetFolder(IShellItem i); void GetFolder(out IShellItem i); void GetCurrentSelection(out IShellItem i);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string s); void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string s);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string s); void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string s); void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string s);
        void GetResult(out IShellItem i);
    }
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem {
        void BindToHandler(IntPtr bc, ref Guid bhid, ref Guid riid, out IntPtr ppv); void GetParent(out IShellItem p);
        void GetDisplayName(uint sigdn, [MarshalAs(UnmanagedType.LPWStr)] out string name);
    }
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr bc, ref Guid riid, out IShellItem item);
    // Gibt den gewählten Pfad zurück, null bei Abbruch.
    public static string Pick(IntPtr owner, string title, string start) {
        var d = (IFileDialog)new Dlg();
        try {
            uint o; d.GetOptions(out o); d.SetOptions(o | 0x20 | 0x40);   // PICKFOLDERS, FORCEFILESYSTEM
            d.SetTitle(title);
            if (!String.IsNullOrEmpty(start)) {
                var iid = typeof(IShellItem).GUID; IShellItem s;
                SHCreateItemFromParsingName(start, IntPtr.Zero, ref iid, out s); d.SetFolder(s);
            }
            int hr = d.Show(owner);
            if (hr == unchecked((int)0x800704C7)) return null;            // abgebrochen
            Marshal.ThrowExceptionForHR(hr);
            IShellItem r; d.GetResult(out r); string p; r.GetDisplayName(0x80058000, out p); return p;
        } finally { Marshal.ReleaseComObject(d); }
    }
}
'@
function Pick-Folder($desc, $start) {
    if (-not ('FolderDialog' -as [type])) { Add-Type -TypeDefinition $FolderDialogCode }
    # Den nächsten vorhandenen Ordner öffnen, falls der eingetragene noch nicht existiert
    while ($start -and -not (Test-Path -LiteralPath $start)) { $start = Split-Path $start }
    $hwnd = (New-Object Windows.Interop.WindowInteropHelper $form).Handle
    [FolderDialog]::Pick($hwnd, $desc, $start)
}
function Load-Folder($path) {
    $files = @(Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\(System Volume Information|\$RECYCLE\.BIN)\\' })
    $cfg.quelle = $path; $lblSrc.FontStyle = 'Normal'; $lblSrc.Text = "$path   ($($files.Count) Dateien)"
    Load-Files $files $path
}

$btnFolder.Add_Click({ $p = Pick-Folder 'Ordner auf der Kamera wählen (z. B. DCIM). Unterordner werden mitgenommen.' $cfg.quelle; if ($p) { Load-Folder $p } })
$btnFiles.Add_Click({
    $d = New-Object Microsoft.Win32.OpenFileDialog
    $d.Multiselect = $true; $d.Filter = 'Videos (*.mp4;*.mov)|*.mp4;*.mov|Alle Dateien (*.*)|*.*'
    if ($cfg.quelle -and (Test-Path -LiteralPath $cfg.quelle)) { $d.InitialDirectory = $cfg.quelle }
    if ($d.ShowDialog($form) -eq $true) {
        $files = @($d.FileNames | ForEach-Object { Get-Item -LiteralPath $_ })
        $base = Split-Path $d.FileNames[0]; $cfg.quelle = $base
        $lblSrc.FontStyle = 'Normal'; $lblSrc.Text = "$($files.Count) einzelne Dateien aus $base"
        Load-Files $files $base
    }
})
$tbEx.Add_TextChanged({ Apply-Exclude })
$lv.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($s, $e)
    if ($e.OriginalSource -is [Windows.Controls.CheckBox]) { Update-Summary }
})
$lv.Add_PreviewKeyDown({
    if ($_.Key -ne [Windows.Input.Key]::Space -or $script:running -or $_.OriginalSource -is [Windows.Controls.CheckBox] -or $lv.SelectedItems.Count -eq 0) { return }
    $_.Handled = $true
    foreach ($r in @($lv.SelectedItems)) { $r.Checked = -not $r.Checked }
    Update-Summary
})
$btnOnlyBk.Add_Click({ $script:bulk = $true; foreach ($r in @($lv.SelectedItems)) { Set-Action $r $true }; $script:bulk = $false; Update-Summary })
$btnComp.Add_Click({ $script:bulk = $true; foreach ($r in @($lv.SelectedItems)) { Set-Action $r $false }; $script:bulk = $false; Update-Summary })

# Rechtsklick-Menü auf der Liste
$miBk.Add_Click({ $script:bulk = $true; foreach ($r in @($lv.SelectedItems)) { Set-Action $r $true }; $script:bulk = $false; Update-Summary })
$miComp.Add_Click({ $script:bulk = $true; foreach ($r in @($lv.SelectedItems)) { Set-Action $r $false }; $script:bulk = $false; Update-Summary })
$miOn.Add_Click({ $script:bulk = $true; foreach ($r in @($lv.SelectedItems)) { $r.Checked = $true }; $script:bulk = $false; Update-Summary })
$miOff.Add_Click({ $script:bulk = $true; foreach ($r in @($lv.SelectedItems)) { $r.Checked = $false }; $script:bulk = $false; Update-Summary })
function Update-Menu {
    # Nur anbieten, was bei mindestens einer markierten Datei etwas ändert; der Rest bleibt sichtbar, aber grau.
    $sel = @($lv.SelectedItems)
    $miOn.IsEnabled   = @($sel | Where-Object { -not $_.Checked }).Count -gt 0
    $miOff.IsEnabled  = @($sel | Where-Object { $_.Checked }).Count -gt 0
    $miBk.IsEnabled   = @($sel | Where-Object { -not ($_.Checked -and $_.OnlyBackup) }).Count -gt 0
    $miComp.IsEnabled = @($sel | Where-Object { -not ($_.Checked -and -not $_.OnlyBackup) }).Count -gt 0
}
$lv.Add_ContextMenuOpening({ if ($script:running -or $lv.SelectedItems.Count -eq 0) { $_.Handled = $true; return }; Update-Menu })
$btnAll.Add_Click({ $script:bulk = $true; foreach ($r in $rows) { if (-not $r.Excluded) { $r.Checked = $true } }; $script:bulk = $false; Update-Summary })
$tbBk.Add_TextChanged({
    $auto = Auto-Comp $tbBk.Text
    if ($auto -and (-not $tbComp.Text.Trim() -or $tbComp.Text.Trim().TrimEnd('\') -eq ([string]$script:lastAuto).TrimEnd('\'))) { $tbComp.Text = $auto }
    $script:lastAuto = $auto
})
$btnBk.Add_Click({ $p = Pick-Folder 'Ordner für die Originale auf dem NAS (z. B. ...\2026\11 November\Radfahren)' $tbBk.Text; if ($p) { $tbBk.Text = $p } })
$btnComp2.Add_Click({ $p = Pick-Folder 'Ordner für die komprimierten Dateien' $tbComp.Text; if ($p) { $tbComp.Text = $p } })

function Set-Running($on) {
    $script:running = $on
    $lv.Tag = -not $on
    foreach ($c in @($btnFolder, $btnFiles, $tbEx, $cbDel, $btnOnlyBk, $btnComp, $btnAll, $cbKeep, $cbDelSrc, $tbBk, $btnBk, $tbComp, $btnComp2, $cbQP, $cbPreset, $btnStart)) { $c.IsEnabled = -not $on }
    $btnPause.IsEnabled = $on; $btnCancel.IsEnabled = $on; $btnPause.Content = 'Pause'
}
function Save-Cfg {
    $cfg.ausschliessen = $tbEx.Text; $cfg.loeschen = [bool]$cbDel.IsChecked; $cfg.origAuch = [bool]$cbKeep.IsChecked; $cfg.quelleLoeschen = [bool]$cbDelSrc.IsChecked
    $cfg.sichernNach = $tbBk.Text.Trim(); $cfg.kompNach = $tbComp.Text.Trim(); $cfg.qp = [int]$cbQP.SelectedItem; $cfg.preset = [string]$cbPreset.SelectedItem
    $cfg.design = [string]$cbTheme.SelectedItem
    try { $cfg | ConvertTo-Json | Set-Content -LiteralPath $CfgFile -Encoding UTF8 } catch {}
}
function Msg($t, $icon = 'Information', $btn = 'OK') {
    $dlg = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CamOffload" SizeToContent="WidthAndHeight" MinWidth="340" MaxWidth="560" ResizeMode="NoResize" ShowInTaskbar="False"
        Background="{DynamicResource Bg}" Foreground="{DynamicResource Text}" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True" TextOptions.TextFormattingMode="Display">
  <StackPanel Margin="20,18,20,16">
    <ScrollViewer VerticalScrollBarVisibility="Auto" MaxHeight="440">
      <TextBlock x:Name="tb" TextWrapping="Wrap" MaxWidth="500" Foreground="{DynamicResource Text}"/>
    </ScrollViewer>
    <StackPanel x:Name="sp" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0"/>
  </StackPanel>
</Window>
'@)
    if ($form -and $form.IsVisible) { $dlg.Owner = $form; $dlg.WindowStartupLocation = 'CenterOwner' } else { $dlg.WindowStartupLocation = 'CenterScreen' }
    if ($form -and $form.Icon) { $dlg.Icon = $form.Icon }
    $dlg.Add_SourceInitialized({ param($s) Apply-TitleBar $s })
    $dlg.FindName('tb').Text = [string]$t
    $sp = $dlg.FindName('sp')
    $dlg.Tag = if ($btn -eq 'YesNo') { 'No' } else { 'OK' }
    $accentStyle = $wpfApp.FindResource('AccentButton')
    if ($btn -eq 'YesNo') {
        $bYes = New-Object Windows.Controls.Button; $bYes.Content = 'Ja'; $bYes.MinWidth = 88; $bYes.Margin = New-Object Windows.Thickness(0, 0, 8, 0)
        $bYes.Add_Click({ param($s) $w = [Windows.Window]::GetWindow($s); $w.Tag = 'Yes'; $w.Close() })
        $bNo = New-Object Windows.Controls.Button; $bNo.Content = 'Nein'; $bNo.MinWidth = 88; $bNo.IsDefault = $true; $bNo.IsCancel = $true; $bNo.Style = $accentStyle
        $bNo.Add_Click({ param($s) $w = [Windows.Window]::GetWindow($s); $w.Tag = 'No'; $w.Close() })
        [void]$sp.Children.Add($bYes); [void]$sp.Children.Add($bNo)
        $dlg.Add_Loaded({ param($s) [void]$s.FindName('sp').Children[1].Focus() })
    } else {
        $bOk = New-Object Windows.Controls.Button; $bOk.Content = 'OK'; $bOk.MinWidth = 88; $bOk.IsDefault = $true; $bOk.IsCancel = $true; $bOk.Style = $accentStyle
        $bOk.Add_Click({ param($s) [Windows.Window]::GetWindow($s).Close() })
        [void]$sp.Children.Add($bOk)
        $dlg.Add_Loaded({ param($s) [void]$s.FindName('sp').Children[0].Focus() })
    }
    [void]$dlg.ShowDialog()
    $dlg.Tag
}

$btnStart.Add_Click({
    $sel = @($rows | Where-Object { $_.Checked })
    if (-not $sel) { [void](Msg 'Keine Dateien ausgewählt.' 'Warning'); return }
    $comp = $tbComp.Text.Trim(); $bk = $tbBk.Text.Trim()
    $nComp  = @($sel | Where-Object { -not $_.OnlyBackup }).Count
    $needBk = [bool]$cbKeep.IsChecked -or @($sel | Where-Object { $_.OnlyBackup }).Count -gt 0
    if ($nComp -and -not $comp) { [void](Msg 'Bitte einen Ordner für die komprimierten Dateien angeben.' 'Warning'); return }
    if ($needBk -and -not $bk) { [void](Msg 'Bitte einen Ordner für die Originale angeben.' 'Warning'); return }
    if ([bool]$cbKeep.IsChecked -and $nComp -and $bk.TrimEnd('\') -eq $comp.TrimEnd('\')) { [void](Msg 'Originale und komprimierte Dateien brauchen verschiedene Ordner.' 'Warning'); return }
    if ($nComp -gt 0) {
        $missTools = @('ffmpeg', 'ffprobe' | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
        if ($missTools) {
            [void](Msg ("Fehlende Programme im PATH: {0}`n`nBitte FFmpeg installieren (z. B. winget install Gyan.FFmpeg) und CamOffload neu starten." -f ($missTools -join ', ')) 'Error'); return
        }
    }
    $dupes = @($sel | Group-Object { $_.File.Name } | Where-Object Count -gt 1)
    if ($dupes) { [void](Msg ("Gleicher Dateiname mehrfach ausgewählt (alles landet in einem Ordner):`n`n" + (($dupes | ForEach-Object Name) -join "`n")) 'Warning'); return }

    # Vorab-Check: Quelle erreichbar?
    $missing = @($sel | Where-Object { -not (Test-Path -LiteralPath $_.File.FullName -ErrorAction SilentlyContinue) })
    if ($missing) {
        $names = ($missing | Select-Object -First 10 | ForEach-Object { $_.File.FullName }) -join "`n"
        if ($missing.Count -gt 10) { $names += "`n... und $($missing.Count - 10) weitere" }
        [void](Msg ("{0} ausgewählte Datei(en) sind nicht erreichbar (Laufwerk getrennt?):`n`n{1}" -f $missing.Count, $names) 'Error'); return
    }

    try { foreach ($d in @($TempDir) + @(if ($nComp) { $comp }) + @(if ($needBk) { $bk })) { New-Item -ItemType Directory -Force -Path $d -ErrorAction Stop | Out-Null } }
    catch { [void](Msg "Ordner nicht erreichbar:`n$($_.Exception.Message)" 'Error'); return }

    # Vorab-Check: freier Speicherplatz auf TempDir und lokalen Ziellaufwerken (SMB-Pfade werden sicher übersprungen)
    $getFree = { param($p) try { $r = [IO.Path]::GetPathRoot($p); if ($r -and $r -match '^[A-Za-z]:\\$') { (New-Object IO.DriveInfo $r).AvailableFreeSpace } else { $null } } catch { $null } }
    $spaceWarns = @()
    $tempFree = & $getFree $TempDir
    $maxJob = $sel | Sort-Object { $_.File.Length * $(if ($_.OnlyBackup) { 1 } else { 2 }) } -Descending | Select-Object -First 1
    $tempNeed = if ($maxJob) { [double]$maxJob.File.Length * $(if ($maxJob.OnlyBackup) { 1 } else { 2 }) + 5GB } else { 0 }
    if ($null -ne $tempFree -and $tempFree -lt $tempNeed) {
        $spaceWarns += ('Temp-Ordner ({0}): {1:N1} GB frei, empfohlen für größte Datei mind. {2:N1} GB.' -f $TempDir, ($tempFree / 1GB), ($tempNeed / 1GB))
    }
    $destNeed = @{}
    foreach ($s in $sel) {
        $target = if ($s.OnlyBackup) { Join-Path $bk $s.File.Name } else { Join-Path $comp $s.File.Name }
        if (Test-Path -LiteralPath $target -ErrorAction SilentlyContinue) { continue }
        if ($s.OnlyBackup -or [bool]$cbKeep.IsChecked) {
            $rk = ([IO.Path]::GetPathRoot($bk)).ToUpperInvariant()
            if ($rk -match '^[A-Z]:\\$') { $destNeed[$rk] = [double]$destNeed[$rk] + $s.File.Length }
        }
        if (-not $s.OnlyBackup) {
            $rk = ([IO.Path]::GetPathRoot($comp)).ToUpperInvariant()
            if ($rk -match '^[A-Z]:\\$') { $destNeed[$rk] = [double]$destNeed[$rk] + ($s.File.Length * 0.75) }
        }
    }
    foreach ($rk in $destNeed.Keys) {
        $df = & $getFree $rk
        if ($null -ne $df -and $df -lt $destNeed[$rk]) {
            $spaceWarns += ('Ziel {0}: {1:N1} GB frei, geschätzter Bedarf ca. {2:N1} GB.' -f $rk, ($df / 1GB), ($destNeed[$rk] / 1GB))
        }
    }
    if ($spaceWarns) {
        if ((Msg ("Speicherplatz-Warnung:`n`n" + ($spaceWarns -join "`n") + "`n`nTrotzdem starten?") 'Warning' 'YesNo') -ne 'Yes') { return }
    }

    $del = @()
    if ([bool]$cbDel.IsChecked) {
        $ex = @($rows | Where-Object { $_.Excluded -and -not $_.Checked })
        if ($ex) {
            $gb = ($ex | ForEach-Object { $_.File.Length } | Measure-Object -Sum).Sum / 1GB
            $names = ($ex | Select-Object -First 12 | ForEach-Object { $_.File.Name }) -join "`n"
            if ($ex.Count -gt 12) { $names += "`n... und $($ex.Count - 12) weitere" }
            $r = Msg ("Nach einem vollständigen Durchlauf werden {0} ausgeschlossene Dateien ({1:N2} GB) ENDGÜLTIG von der Quelle gelöscht (kein Papierkorb):`n`n{2}`n`nFortfahren?" -f $ex.Count, $gb, $names) 'Warning' 'YesNo'
            if ($r -ne 'Yes') { return }
            $del = @($ex | ForEach-Object { $_.File.FullName })
        }
    }
    if ([bool]$cbDelSrc.IsChecked) {
        $gb = ($sel | ForEach-Object { $_.File.Length } | Measure-Object -Sum).Sum / 1GB
        $t = "Nach einem vollständigen Durchlauf werden die ausgewählten Videos ({0}, {1:N1} GB) ENDGÜLTIG von der Quelle gelöscht (kein Papierkorb), aber nur die, deren Kopie im Ziel per Prüfsumme bestätigt ist. Fehlgeschlagene bleiben auf der Quelle." -f $sel.Count, $gb
        if ($nComp -and -not [bool]$cbKeep.IsChecked) { $t += "`n`nACHTUNG: Von {0} Videos wird nur die komprimierte Fassung behalten. Deren Original ist danach weg." -f $nComp }
        if ((Msg ($t + "`n`nFortfahren?") 'Warning' 'YesNo') -ne 'Yes') { return }
    }

    $jobs = New-Object Collections.ArrayList
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $r = $rows[$i]
        if ($r.Checked) {
            $f = $r.File
            [void]$jobs.Add(@{ Index = $i; Name = $f.Name; Src = $f.FullName; Size = $f.Length; CT = $f.CreationTime; WT = $f.LastWriteTime; OnlyBackup = [bool]$r.OnlyBackup; Status = 'wartet' })
            $r.Status = 'wartet'
        } elseif (-not $r.Excluded) {
            $r.Status = 'nicht ausgewählt'
        }
    }
    Save-Cfg
    $script:S = [hashtable]::Synchronized(@{
        Jobs = $jobs; Log = New-Object 'Collections.Concurrent.ConcurrentQueue[string]'
        TempDir = $TempDir; LogDir = (Join-Path $App 'logs'); TempoFile = (Join-Path $App 'tempo.json')
        Backup = [bool]$cbKeep.IsChecked; BackupDir = $bk; DeleteVerified = [bool]$cbDelSrc.IsChecked; AppName = 'CamOffload'; CompDir = $comp; QP = [int]$cbQP.SelectedItem; Preset = [string]$cbPreset.SelectedItem; MinMbps = 50
        DeleteList = $del; BatchSrc = $BatchSrc; BatchDst = $BatchDst; BatchState = $BatchState
        Pause = $false; Cancel = $false; DestGone = $false; Done = $false; TxtCopy = ''; TxtEnc = ''; TxtUp = ''
        BytesTotal = [double](($jobs | ForEach-Object { $_.Size } | Measure-Object -Sum).Sum); BytesDone = 0.0; BytesOut = 0.0; CountDone = 0; CountSkip = 0; CountFail = 0
    })
    $tbLog.Clear()
    $script:ps = [PowerShell]::Create()
    [void]$script:ps.AddScript((Get-Content -LiteralPath (Join-Path $App 'worker.ps1') -Raw)).AddArgument($script:S)
    $script:handle = $script:ps.BeginInvoke()
    Set-Running $true; $timer.Start()
})
$btnPause.Add_Click({
    $script:S.Pause = -not $script:S.Pause
    $btnPause.Content = $(if ($script:S.Pause) { 'Weiter' } else { 'Pause' })
    $tbLog.AppendText($(if ($script:S.Pause) { "Pause angefordert: die laufenden Videos werden noch fertig gemacht.`r`n" } else { "Pause aufgehoben.`r`n" }))
    $tbLog.ScrollToEnd()
})
$btnCancel.Add_Click({
    if ((Msg 'Sofort abbrechen? Die gerade bearbeitete Datei wird beim nächsten Start neu gemacht.' 'Question' 'YesNo') -eq 'Yes') { $script:S.Cancel = $true }
})

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(500)
$timer.Add_Tick({
    $S = $script:S; if (-not $S) { return }
    $line = $null; $added = $false
    while ($S.Log.TryDequeue([ref]$line)) { $tbLog.AppendText($line + "`r`n"); $added = $true }
    if ($added) { $tbLog.ScrollToEnd() }
    foreach ($j in $S.Jobs) { $r = $rows[$j.Index]; if ($r.Status -ne $j.Status) { $r.Status = $j.Status } }
    $pb.Value = [int][math]::Min(1000, 1000.0 * $S.BytesDone / [math]::Max([double]1, [double]$S.BytesTotal))
    Set-Progress 'Copy' $S.TxtCopy
    Set-Progress 'Enc'  $S.TxtEnc
    Set-Progress 'Up'   $S.TxtUp
    $form.Title = 'CamOffload  -  {0}/{1} fertig' -f ($S.CountDone + $S.CountSkip), $S.Jobs.Count
    $pauseLbl = if ($S.Pause) { 'Weiter' } else { 'Pause' }
    if ($btnPause.Content -ne $pauseLbl) { $btnPause.Content = $pauseLbl }
    if ($S.Done -or $script:handle.IsCompleted) {
        $timer.Stop()
        $added = $false
        while ($S.Log.TryDequeue([ref]$line)) { $tbLog.AppendText($line + "`r`n"); $added = $true }
        foreach ($e in $script:ps.Streams.Error) { $tbLog.AppendText("FEHLER (intern): $e`r`n"); $added = $true }
        if ($added) { $tbLog.ScrollToEnd() }
        $script:ps.Dispose(); $script:running = $false
        Set-Running $false
        $form.Title = 'CamOffload'
        Set-Progress 'Copy' ''; Set-Progress 'Enc' ''; Set-Progress 'Up' ''
        if (-not $S.Pause -and -not $S.Cancel) { [Media.SystemSounds]::Asterisk.Play() }
    }
})
$form.Add_Closing({
    if ($script:running) {
        if ((Msg 'Es läuft noch. Abbrechen und schließen?' 'Question' 'YesNo') -ne 'Yes') { $_.Cancel = $true; return }
        $script:S.Cancel = $true
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (-not $script:handle.IsCompleted -and $sw.Elapsed.TotalSeconds -lt 20) { Start-Sleep -Milliseconds 200; Do-Events }
    }
    if (-not $SelfTest) { Save-Cfg }
})

if ($SelfTest) {
    if ($SelfTestFolder) {
        Load-Folder $SelfTestFolder
        $tbEx.Text = '*.LRF;*slow_motion_001*'
        if ($rows.Count -gt 1) { [void]$lv.SelectedItems.Add($rows[1]); Set-Action $rows[1] $true }
        if ($rows.Count -gt 5) { $rows[5].Checked = $false }
    }
    $form.WindowStartupLocation = 'Manual'; $form.Left = -3000; $form.Top = -3000; $form.Show(); Do-Events
    Update-Summary
    if ($SelfTestFolder -and $rows.Count -gt 5) {
        foreach ($case in @(@(0), @(1), @(2), @(5), @(0, 1), @(0, 5))) {
            $lv.SelectedItems.Clear(); foreach ($n in $case) { [void]$lv.SelectedItems.Add($rows[$n]) }; Update-Menu
            "Zeilen {0,-5} [{1}]  -> Haken setzen:{2,-5} Haken entfernen:{3,-5} nur sichern:{4,-5} komprimieren:{5}" -f ($case -join ','), (($case | ForEach-Object { $r = $rows[$_]; '{0}/{1}' -f $(if ($r.Checked) { 'an' } else { 'aus' }), $r.Action }) -join ' '), $miOn.IsEnabled, $miOff.IsEnabled, $miBk.IsEnabled, $miComp.IsEnabled
        }
    }
    $n1 = if ($rows.Count -gt 0) { $rows[0].Name } else { 'DJI_20260405_112410_0042_D.MP4' }
    $n2 = if ($rows.Count -gt 1) { $rows[1].Name } else { 'DJI_20260405_112002_0041_D.MP4' }
    Set-Progress 'Copy' ("$n1`tholen`t68 %`t0,73 / 1,06 GB")
    Set-Progress 'Enc'  ("$n2`t3,42x`t54 %`tnoch 0min 28s")
    Set-Progress 'Up'   ''
    $form.UpdateLayout(); Do-Events
    $vis = [Windows.Media.VisualTreeHelper]::GetChild($form, 0)
    if (-not $vis) { $vis = $form }
    $dpi = [Windows.Media.VisualTreeHelper]::GetDpi($form)
    $w = [int][math]::Max(1, [math]::Ceiling($vis.ActualWidth * $dpi.DpiScaleX))
    $h = [int][math]::Max(1, [math]::Ceiling($vis.ActualHeight * $dpi.DpiScaleY))
    $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap($w, $h, $dpi.PixelsPerInchX, $dpi.PixelsPerInchY, [Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($vis)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $out = Join-Path $App 'selftest.png'
    $fs = [IO.File]::Create($out)
    try { $enc.Save($fs) } finally { $fs.Dispose() }
    $form.Close(); "GUI OK -> $out"; return
}
if ($cfg.quelle -and (Test-Path -LiteralPath $cfg.quelle -ErrorAction SilentlyContinue)) { $lblSrc.FontStyle = 'Italic'; $lblSrc.Text = "Vorschlag: $($cfg.quelle)  (mit 'Ordner wählen' laden)" }
[void]$form.ShowDialog()
