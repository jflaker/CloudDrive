Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Write-Output 'Testing Companion Pairing Service...'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'src\services\SettingsManager.ps1')
. (Join-Path $repoRoot 'src\services\CompanionPairingService.ps1')

$passed = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERT FAILED: $Message" }
    $script:passed++
    Write-Output "  [PASS] $Message"
}

$defaults = Get-DefaultSettings
Assert-True ($defaults.Contains('CompanionEnabled') -and $defaults.CompanionEnabled -eq $false) 'CompanionEnabled defaults to false'
Assert-True ($defaults.Contains('CompanionAllowedFolders')) 'CompanionAllowedFolders exists in defaults'

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('nscd_pair_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$okFolder = Join-Path $tmpRoot 'Docs'
$credFolder = Join-Path (Join-Path $tmpRoot 'NSCloudDrive') 'credentials'
$cfgFolder = Join-Path (Join-Path $tmpRoot 'ns-clouddrive') 'config'
$stateFolder = Join-Path (Join-Path $tmpRoot 'ns-clouddrive') 'state'
$sshFolder = Join-Path $tmpRoot '.ssh'
[void](New-Item -ItemType Directory -Path $okFolder -Force)
[void](New-Item -ItemType Directory -Path $credFolder -Force)
[void](New-Item -ItemType Directory -Path $cfgFolder -Force)
[void](New-Item -ItemType Directory -Path $stateFolder -Force)
[void](New-Item -ItemType Directory -Path $sshFolder -Force)
try {
    Assert-True (Test-CompanionAllowedFolderSafe -FolderPath $okFolder) 'Allows normal user folder'
    Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath $credFolder)) 'Blocks NSCloudDrive credentials directory'
    Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath $cfgFolder)) 'Blocks ns-clouddrive config directory'
    Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath $stateFolder)) 'Blocks ns-clouddrive state directory'
    Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath $sshFolder)) 'Blocks .ssh directory'
    Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath '/etc')) 'Blocks POSIX /etc directory on all OSes'
    Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath 'C:\Windows\System32')) 'Blocks Windows System32 directory'

    # Windows NTFS junction escape test (best-effort; runs on Windows without admin rights)
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Unix) {
        $juncPath = Join-Path $tmpRoot 'SneakyJunction'
        try {
            New-Item -ItemType Junction -Path $juncPath -Target $credFolder -ErrorAction Stop | Out-Null
            Assert-True (-not (Test-CompanionAllowedFolderSafe -FolderPath $juncPath)) 'Blocks NTFS junction targeting credentials directory'
        } catch {
            Write-Output "  [SKIP] Junction test unavailable: $($_.Exception.Message)"
        }
    }

    $preview = New-CompanionPairingPreview -Port 54321 -AllowedFolders @($okFolder, $credFolder)
    Assert-True ($preview.Pin -match '^[0-9]{6}$') 'Generates 6-digit confirmation PIN'
    Assert-True (@($preview.AllowedFolders).Count -eq 1) 'Filters forbidden folder out of pairing preview'

    # Paired devices read & revoke
    $stateDir = Join-Path $tmpRoot 'state'
    [void](New-Item -ItemType Directory -Path $stateDir -Force)
    $devFile = Join-Path $stateDir 'paired-devices.json'
    $devId = [Guid]::NewGuid().ToString('D')
    $sample = [ordered]@{
        $devId = [ordered]@{
            id = $devId
            name = 'Pixel 9'
            mode = 'pc-bridge'
            tokenHash = ('a' * 64)
            pairedAt = '2026-12-24T12:00:00Z'
            lastSeenAt = '2026-12-24T12:00:00Z'
        }
    }
    [System.IO.File]::WriteAllText($devFile, ($sample | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
    $listed = @(Get-CompanionPairedDevices -DataDirectoryOverride $tmpRoot)
    Assert-True ($listed.Count -eq 1 -and $listed[0].Name -eq 'Pixel 9') 'Reads paired device metadata safely'
    Assert-True (-not ($listed[0].Contains('tokenHash'))) 'Never exposes tokenHash in device list'
    Assert-True (Remove-CompanionPairedDevice -DeviceId $devId -DataDirectoryOverride $tmpRoot) 'Revokes paired device'
    Assert-True (@(Get-CompanionPairedDevices -DataDirectoryOverride $tmpRoot).Count -eq 0) 'Device list empty after revocation'

    # QR generation with TEMP unset (Linux) and set.
    # Stub only the optional Pillow dependency so this runs without extra packages.
    $savedTemp = [System.Environment]::GetEnvironmentVariable('TEMP', 'Process')
    $savedPythonPath = [System.Environment]::GetEnvironmentVariable('PYTHONPATH', 'Process')
    $originalConvertToWinArg = (Get-Item -LiteralPath 'function:ConvertTo-WinArg').ScriptBlock
    $qrRecordedPaths = New-Object System.Collections.Generic.List[string]
    $qrStub = @'
import sys
import types

pil = types.ModuleType("PIL")
image = types.ModuleType("PIL.Image")
draw = types.ModuleType("PIL.ImageDraw")

class StubImage:
    def save(self, path, format):
        with open(path, "wb") as f:
            f.write(b"test image")

class StubDraw:
    def rectangle(self, *args, **kwargs):
        pass

image.new = lambda *args: StubImage()
draw.Draw = lambda *args: StubDraw()
pil.Image = image
pil.ImageDraw = draw
sys.modules.update({"PIL": pil, "PIL.Image": image, "PIL.ImageDraw": draw})
'@
    [System.IO.File]::WriteAllText((Join-Path $tmpRoot 'sitecustomize.py'), $qrStub, [System.Text.UTF8Encoding]::new($false))
    try {
        [System.Environment]::SetEnvironmentVariable('PYTHONPATH', $tmpRoot, 'Process')
        function ConvertTo-WinArg {
            param([Parameter(Mandatory = $true)][string]$Value)
            $qrRecordedPaths.Add($Value)
            return (& $originalConvertToWinArg -Value $Value)
        }
        foreach ($tempMode in @('unset', 'set')) {
            if ($tempMode -eq 'unset') {
                [System.Environment]::SetEnvironmentVariable('TEMP', $null, 'Process')
            } else {
                [System.Environment]::SetEnvironmentVariable('TEMP', $tmpRoot, 'Process')
            }
            $qrOut = Join-Path $tmpRoot ('qr-' + $tempMode + '.png')
            $qrRecordedPaths.Clear()
            $qrOk = New-CompanionQrPng -PayloadJson '{"test":true}' -OutputPath $qrOut
            Assert-True ($qrOk -eq $true -and (Test-Path -LiteralPath $qrOut -PathType Leaf)) "Generates QR PNG when TEMP is $tempMode"
            $qrPayload = $qrRecordedPaths[1]
            Assert-True ((Split-Path -Parent $qrPayload).TrimEnd([char[]]@('/', '\')) -eq [System.IO.Path]::GetTempPath().TrimEnd([char[]]@('/', '\'))) "Uses system temp directory for QR payload when TEMP is $tempMode"
            Assert-True (-not (Test-Path -LiteralPath $qrPayload)) "Removes QR payload after success when TEMP is $tempMode"

            $qrRecordedPaths.Clear()
            $qrBadOut = Join-Path (Join-Path $tmpRoot 'missing') 'qr.png'
            $qrFailed = New-CompanionQrPng -PayloadJson '{"test":true}' -OutputPath $qrBadOut
            Assert-True ($qrFailed -eq $false) "Reports QR generation failure when TEMP is $tempMode"
            Assert-True (-not (Test-Path -LiteralPath $qrRecordedPaths[1])) "Removes QR payload after failure when TEMP is $tempMode"
        }
    } finally {
        Set-Item -LiteralPath 'function:ConvertTo-WinArg' -Value $originalConvertToWinArg
        [System.Environment]::SetEnvironmentVariable('TEMP', $savedTemp, 'Process')
        [System.Environment]::SetEnvironmentVariable('PYTHONPATH', $savedPythonPath, 'Process')
    }

    # ASCII check on main UI
    $uiPath = Join-Path $repoRoot 'src\NSCloudDrive.ps1'
    $nonAscii = @([System.IO.File]::ReadAllBytes($uiPath) | Where-Object { $_ -gt 127 }).Count
    Assert-True ($nonAscii -eq 0) 'src/NSCloudDrive.ps1 remains 100% 7-bit ASCII'

    Write-Output "  [PASS] Companion pairing suite passed ($passed assertions)."
} finally {
    if (Test-Path -LiteralPath $tmpRoot) { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
