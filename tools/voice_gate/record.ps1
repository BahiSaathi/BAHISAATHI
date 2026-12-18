# Record the default microphone to a 16 kHz mono 16-bit WAV with Windows' own MCI
# (winmm.dll) -- nothing installed. Usage: record.ps1 -Out C:\path\file.wav -Seconds 120
param([Parameter(Mandatory)][string]$Out, [Parameter(Mandatory)][int]$Seconds)

Add-Type -Namespace Win -Name Mci -MemberDefinition @'
[DllImport("winmm.dll", CharSet = CharSet.Unicode)]
public static extern int mciSendString(string cmd, System.Text.StringBuilder ret, int len, IntPtr cb);
'@

function Invoke-Mci([string]$cmd) {
    $buf = New-Object System.Text.StringBuilder 256
    $rc = [Win.Mci]::mciSendString($cmd, $buf, 256, [IntPtr]::Zero)
    if ($rc -ne 0) { throw "MCI '$cmd' failed with code $rc" }
}

New-Item -ItemType Directory -Force (Split-Path $Out) | Out-Null
Invoke-Mci "open new type waveaudio alias bahirec"
try {
    Invoke-Mci "set bahirec bitspersample 16 channels 1 samplespersec 16000 bytespersec 32000 alignment 2"
    Invoke-Mci "record bahirec"
    Write-Output ("recording {0} s -> {1} (started {2:HH:mm:ss})" -f $Seconds, $Out, (Get-Date))
    Start-Sleep -Seconds $Seconds
    Invoke-Mci "stop bahirec"
    Invoke-Mci "save bahirec `"$Out`""
} finally {
    $null = [Win.Mci]::mciSendString("close bahirec", $null, 0, [IntPtr]::Zero)
}
$f = Get-Item $Out
Write-Output ("saved {0} ({1:N0} bytes, finished {2:HH:mm:ss})" -f $f.FullName, $f.Length, (Get-Date))
