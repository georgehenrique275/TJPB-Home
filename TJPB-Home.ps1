#Requires -Version 5.1
<#
.SYNOPSIS
    Painel de Ferramentas DITEC (WinForms)
.DESCRIPTION
    Interface gráfica para instalação e configuração do RustDesk DITEC.
    Publique este arquivo em um repositório GitHub e use a URL Raw para distribuição.
#>
[CmdletBinding()]
param(
    [switch]$Worker,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
# Mantém o conteúdo quando o painel é aberto com "irm ... | iex".
# Nesse modo não há um arquivo em disco para o processo auxiliar reutilizar.
$script:PanelSource = $MyInvocation.MyCommand.ScriptBlock.ToString()

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-DitecLog {
    param([Parameter(Mandatory)][string]$Message, [ValidateSet('INFO', 'OK', 'ERRO')][string]$Type = 'INFO')
    $line = '[{0:HH:mm:ss}] [{1}] {2}' -f (Get-Date), $Type, $Message
    Write-Output $line
    if ($LogPath) { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 }
}

function Get-RustDeskPath {
    foreach ($path in @('C:\Program Files\RustDesk\RustDesk.exe', 'C:\Program Files (x86)\RustDesk\RustDesk.exe')) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    }
    $null
}

function Stop-RustDesk {
    Write-DitecLog 'Encerrando processos e serviço do RustDesk...'
    Get-Process -Name RustDesk -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $service = Get-Service -Name RustDesk -ErrorAction SilentlyContinue
    if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name RustDesk -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
}

function Remove-RustDeskResidues {
    $shortcutName = 'DITEC SUPORTE REMOTO'
    $folders = @(
        'C:\Program Files\RustDesk', 'C:\Program Files (x86)\RustDesk',
        (Join-Path $env:APPDATA 'RustDesk'), (Join-Path $env:LOCALAPPDATA 'RustDesk'),
        'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk',
        'C:\Windows\ServiceProfiles\LocalService\AppData\Local\RustDesk',
        'C:\Windows\ServiceProfiles\NetworkService\AppData\Roaming\RustDesk', 'C:\ProgramData\RustDesk'
    )
    Write-DitecLog 'Removendo instalação e arquivos residuais anteriores...'
    foreach ($folder in $folders) {
        if (Test-Path -LiteralPath $folder) {
            try { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop; Write-DitecLog "Removido: $folder" }
            catch { Write-DitecLog "Não foi possível remover totalmente: $folder" 'ERRO' }
        }
    }
    foreach ($location in @((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\RustDesk'), (Join-Path $env:PUBLIC 'Desktop'), [Environment]::GetFolderPath('Desktop'))) {
        if (Test-Path -LiteralPath $location) {
            Get-ChildItem -LiteralPath $location -Filter '*RustDesk*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $location -Filter "*$shortcutName*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
}

function Uninstall-OldRustDesk {
    $uninstalled = $false
    foreach ($registryPath in @('HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
        $app = Get-ItemProperty -Path $registryPath -ErrorAction SilentlyContinue | Where-Object DisplayName -like '*RustDesk*' | Select-Object -First 1
        if (-not $app -or -not $app.UninstallString) { continue }
        Write-DitecLog 'Desinstalando versão anterior...'
        try {
            if ($app.UninstallString -match '(?i)msiexec') {
                $arguments = ($app.UninstallString -replace '(?i).*?msiexec(?:\.exe)?\s*', '') + ' /qn /norestart'
                $result = Start-Process msiexec.exe -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
                if ($result.ExitCode -notin 0, 1605, 3010) { throw "Código MSI: $($result.ExitCode)" }
            } else {
                Start-Process cmd.exe -ArgumentList "/c `"$($app.UninstallString)`" /quiet /norestart" -Wait -WindowStyle Hidden
            }
            $uninstalled = $true
            break
        } catch { Write-DitecLog "Falha na desinstalação automática: $($_.Exception.Message)" 'ERRO' }
    }
    if ($uninstalled) { Start-Sleep -Seconds 3 }
    Remove-RustDeskResidues
}

function Set-TomlValue {
    param([string]$Content, [string]$Name, [string]$Value, [string]$Section)
    $newLine = '{0} = "{1}"' -f $Name, $Value.Replace('\', '\\').Replace('"', '\"')
    if (-not $Section) {
        $pattern = "(?m)^\s*$([regex]::Escape($Name))\s*=.*$"
        if ([regex]::IsMatch($Content, $pattern)) { return [regex]::Replace($Content, $pattern, $newLine) }
        return ($newLine + "`r`n" + $Content)
    }
    $header = "[$Section]"
    if ($Content -notmatch "(?m)^\[$([regex]::Escape($Section))\]\s*$") { return "$Content`r`n$header`r`n$newLine`r`n" }
    $block = "(?ms)(^\[$([regex]::Escape($Section))\]\s*$)(.*?)(?=^\[|\z)"
    $match = [regex]::Match($Content, $block)
    $key = "(?m)^\s*$([regex]::Escape($Name))\s*=.*$"
    $body = if ([regex]::IsMatch($match.Groups[2].Value, $key)) { [regex]::Replace($match.Groups[2].Value, $key, $newLine) } else { $match.Groups[2].Value + $newLine + "`r`n" }
    $Content.Substring(0, $match.Index) + $match.Groups[1].Value + $body + $Content.Substring($match.Index + $match.Length)
}

function Set-RustDeskConfiguration {
    param([string]$RustDeskPath)
    $idServer = 'suporteremoto.tjpb.jus.br'; $serverKey = 'daYiAp9vSeshJ7VIdZoLmpJGqILXChDzkYpeHOESqKk='
    $installDirectory = Split-Path -Parent $RustDeskPath
    $paths = @(
        (Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml'), (Join-Path $env:APPDATA 'RustDesk\config\RustDesk.toml'),
        (Join-Path $installDirectory 'config\RustDesk2.toml'), (Join-Path $installDirectory 'config\RustDesk.toml'),
        'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml'
    ) | Select-Object -Unique
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    foreach ($path in $paths) {
        try {
            $directory = Split-Path -Parent $path
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
            $content = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw } else { '' }
            $content = Set-TomlValue $content 'rendezvous_server' $idServer
            $content = Set-TomlValue $content 'custom-rendezvous-server' $idServer 'options'
            $content = Set-TomlValue $content 'relay-server' $idServer 'options'
            $content = Set-TomlValue $content 'key' $serverKey 'options'
            [IO.File]::WriteAllText($path, $content, $utf8)
            Write-DitecLog "Configuração gravada: $path"
        } catch { Write-DitecLog "Não foi possível configurar ${path}: $($_.Exception.Message)" 'ERRO' }
    }
}

function Set-RustDeskShortcuts {
    param([string]$RustDeskPath)
    $shell = New-Object -ComObject WScript.Shell
    foreach ($shortcut in @(
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\RustDesk\DITEC SUPORTE REMOTO.lnk'),
        (Join-Path $env:PUBLIC 'Desktop\DITEC SUPORTE REMOTO.lnk')
    )) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $shortcut) -Force | Out-Null
        $link = $shell.CreateShortcut($shortcut); $link.TargetPath = $RustDeskPath
        $link.WorkingDirectory = Split-Path -Parent $RustDeskPath; $link.Description = 'DITEC - Suporte Remoto'; $link.Save()
    }
    Write-DitecLog 'Atalhos do DITEC Suporte Remoto criados.' 'OK'
}

function Invoke-InstallRustDesk {
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Este procedimento requer Windows 64 bits.' }
    $version = '1.4.9'; $url = "https://github.com/rustdesk/rustdesk/releases/download/$version/rustdesk-$version-x86_64.msi"
    $tempDirectory = Join-Path $env:TEMP 'DITEC-RustDesk'; $msiPath = Join-Path $tempDirectory "rustdesk-$version-x86_64.msi"
    try {
        Stop-RustDesk; Uninstall-OldRustDesk
        New-Item -ItemType Directory -Path $tempDirectory -Force | Out-Null
        Write-DitecLog "Baixando RustDesk $version..."
        Invoke-WebRequest -Uri $url -OutFile $msiPath -UseBasicParsing
        if ((Get-Item -LiteralPath $msiPath).Length -lt 1MB) { throw 'O instalador baixado é inválido ou incompleto.' }
        Write-DitecLog 'Instalando RustDesk...'
        $process = Start-Process msiexec.exe -ArgumentList @('/i', "`"$msiPath`"", '/qn', '/norestart', 'DESKTOPSHORTCUTS=0') -Wait -PassThru -WindowStyle Hidden
        if ($process.ExitCode -notin 0, 3010) { throw "A instalação falhou. Código MSI: $($process.ExitCode)" }
        Start-Sleep -Seconds 4; $rustDesk = Get-RustDeskPath
        if (-not $rustDesk) { throw 'RustDesk.exe não foi localizado após a instalação.' }
        Set-RustDeskConfiguration $rustDesk
        $service = Get-Service -Name RustDesk -ErrorAction SilentlyContinue
        if ($service) { Set-Service RustDesk -StartupType Automatic; Start-Service RustDesk -ErrorAction SilentlyContinue }
        Set-RustDeskShortcuts $rustDesk
        Write-DitecLog 'Instalação e padronização concluídas com sucesso.' 'OK'
    } finally {
        if (Test-Path -LiteralPath $tempDirectory) { Remove-Item -LiteralPath $tempDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if ($Worker) {
    try { Invoke-InstallRustDesk; exit 0 } catch { Write-DitecLog $_.Exception.Message 'ERRO'; exit 1 }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not (Test-Administrator)) {
    [System.Windows.Forms.MessageBox]::Show('O Painel DITEC precisa de privilégios de administrador. A janela será reaberta com elevação.', 'Privilégios necessários', 'OK', 'Information') | Out-Null
    $elevationPath = $PSCommandPath
    if (-not $elevationPath -or -not (Test-Path -LiteralPath $elevationPath)) {
        $elevationPath = Join-Path $env:TEMP ('Painel-DITEC-{0}.ps1' -f [guid]::NewGuid())
        [IO.File]::WriteAllText($elevationPath, $script:PanelSource, [Text.UTF8Encoding]::new($false))
    }
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$elevationPath`""
    Start-Process powershell.exe -Verb RunAs -ArgumentList $arguments
    exit
}

[System.Windows.Forms.Application]::EnableVisualStyles()
$scriptPath = $PSCommandPath

$form = [System.Windows.Forms.Form]@{ Text = 'Painel de Ferramentas DITEC'; Size = [Drawing.Size]::new(800, 520); StartPosition = 'CenterScreen'; BackColor = [Drawing.Color]::FromArgb(20, 34, 50); Font = [Drawing.Font]::new('Segoe UI', 10); MaximizeBox = $false }
$title = [System.Windows.Forms.Label]@{ Text = '                         PAINEL DE FERRAMENTAS DITEC'; Location = [Drawing.Point]::new(28, 24); Size = [Drawing.Size]::new(700, 38); ForeColor = [Drawing.Color]::White; Font = [Drawing.Font]::new('Segoe UI Semibold', 20) }
$subtitle = [System.Windows.Forms.Label]@{ Text = 'Utilitários de suporte e configuração'; Location = [Drawing.Point]::new(31, 65); Size = [Drawing.Size]::new(500, 24); ForeColor = [Drawing.Color]::FromArgb(173, 216, 230) }
$button = [System.Windows.Forms.Button]@{ Text = 'INSTALAR DITEC Suporte Remoto'; Location = [Drawing.Point]::new(28, 110); Size = [Drawing.Size]::new(350, 76); BackColor = [Drawing.Color]::FromArgb(0, 120, 160); ForeColor = [Drawing.Color]::White; FlatStyle = 'Flat'; Font = [Drawing.Font]::new('Segoe UI Semibold', 12) }
$comingSoon = [System.Windows.Forms.Button]@{ Text = 'INSTALAR VPN'; Location = [Drawing.Point]::new(397, 110); Size = [Drawing.Size]::new(350, 76); Enabled = $false }
$status = [System.Windows.Forms.Label]@{ Text = 'Pronto. Execute uma ferramenta para iniciar.'; Location = [Drawing.Point]::new(28, 207); Size = [Drawing.Size]::new(720, 28); ForeColor = [Drawing.Color]::LightGreen }
$log = [System.Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(28, 241); Size = [Drawing.Size]::new(719, 190); Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; BackColor = [Drawing.Color]::FromArgb(12, 20, 30); ForeColor = [Drawing.Color]::Gainsboro; Font = [Drawing.Font]::new('Consolas', 9) }
$close = [System.Windows.Forms.Button]@{ Text = 'Fechar'; Location = [Drawing.Point]::new(647, 445); Size = [Drawing.Size]::new(100, 32) }
$form.Controls.AddRange(@($title, $subtitle, $button, $comingSoon, $status, $log, $close))

$timer = [System.Windows.Forms.Timer]::new(); $timer.Interval = 500
$state = [pscustomobject]@{ Process = $null; LogPath = $null; Position = 0 }
$state = [pscustomobject]@{ Process = $null; Job = $null; LogPath = $null; Position = 0 }
$timer.Add_Tick({
    if ($state.LogPath -and (Test-Path -LiteralPath $state.LogPath)) {
        $stream = [IO.File]::Open($state.LogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $stream.Position = $state.Position; $reader = [IO.StreamReader]::new($stream); $text = $reader.ReadToEnd(); $state.Position = $stream.Position; if ($text) { $log.AppendText($text) } } finally { $stream.Dispose() }
    }
    if ($state.Process -and $state.Process.HasExited) {
        $timer.Stop(); $button.Enabled = $true; $close.Enabled = $true
        $status.Text = if ($state.Process.ExitCode -eq 0) { 'Concluído com sucesso.' } else { "Concluído com erro (código $($state.Process.ExitCode))." }
        $status.Text = if ($state.Process.ExitCode -eq 0) { 'Concluído com sucesso.' } else { "Concluído com erro. Consulte o log abaixo (código $($state.Process.ExitCode))." }
        $status.ForeColor = if ($state.Process.ExitCode -eq 0) { [Drawing.Color]::LightGreen } else { [Drawing.Color]::Salmon }
        $state.Process.Dispose(); $state.Process = $null
    }
    if ($state.Job -and $state.Job.State -in @('Completed', 'Failed', 'Stopped')) {
        $timer.Stop(); $button.Enabled = $true; $close.Enabled = $true
        $jobOutput = Receive-Job -Job $state.Job -ErrorVariable jobErrors -ErrorAction SilentlyContinue | Out-String
        if ($jobOutput) { Add-Content -LiteralPath $state.LogPath -Value $jobOutput -Encoding UTF8; $log.AppendText($jobOutput) }
        if ($jobErrors) { $errorText = $jobErrors | Out-String; Add-Content -LiteralPath $state.LogPath -Value $errorText -Encoding UTF8; $log.AppendText($errorText) }
        $ok = $state.Job.State -eq 'Completed'
        $status.Text = if ($ok) { 'Concluído com sucesso.' } else { 'Concluído com erro. Consulte o log abaixo.' }
        $status.ForeColor = if ($ok) { [Drawing.Color]::LightGreen } else { [Drawing.Color]::Salmon }
        Remove-Job -Job $state.Job -Force; $state.Job = $null
    }
})
$button.Add_Click({
    $confirmation = [System.Windows.Forms.MessageBox]::Show('A rotina remove instalações anteriores do RustDesk, baixa e instala a versão padronizada. Deseja continuar?', 'Confirmar instalação', 'YesNo', 'Warning')
    if ($confirmation -ne 'Yes') { return }
    $log.Clear(); $state.LogPath = Join-Path $env:TEMP ('DITEC-{0}.log' -f [guid]::NewGuid()); New-Item -ItemType File -Path $state.LogPath -Force | Out-Null; $state.Position = 0
    $psi = [Diagnostics.ProcessStartInfo]::new(); $psi.FileName = 'powershell.exe'; $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Worker -LogPath `"$($state.LogPath)`""; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $state.Process = [Diagnostics.Process]::Start($psi); $button.Enabled = $false; $close.Enabled = $false; $status.Text = 'Em execução. Acompanhe o log abaixo...'; $status.ForeColor = [Drawing.Color]::Khaki; $timer.Start()
    try {
        $launchPath = $scriptPath
        if (-not $launchPath -or -not (Test-Path -LiteralPath $launchPath)) {
            if ([string]::IsNullOrWhiteSpace($script:PanelSource)) { throw 'Não foi possível obter o conteúdo do painel para iniciar a rotina.' }
            Add-Content -LiteralPath $state.LogPath -Value '[INFO] Painel executado da memória; iniciando rotina em processo de trabalho sem criar script temporário.' -Encoding UTF8
            $state.Job = Start-Job -ScriptBlock {
                param([string]$Source, [string]$WorkerLog)
                & ([scriptblock]::Create($Source)) -Worker -LogPath $WorkerLog
            } -ArgumentList $script:PanelSource, $state.LogPath
            $button.Enabled = $false; $close.Enabled = $false; $status.Text = 'Em execução. Acompanhe o log abaixo...'; $status.ForeColor = [Drawing.Color]::Khaki; $timer.Start()
            return
        }
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = (Get-Command powershell.exe -ErrorAction Stop).Source
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$launchPath`" -Worker -LogPath `"$($state.LogPath)`""
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        Add-Content -LiteralPath $state.LogPath -Value "[INFO] Iniciando rotina: $($psi.FileName) $($psi.Arguments)" -Encoding UTF8
        $state.Process = [Diagnostics.Process]::Start($psi)
        $button.Enabled = $false; $close.Enabled = $false; $status.Text = 'Em execução. Acompanhe o log abaixo...'; $status.ForeColor = [Drawing.Color]::Khaki; $timer.Start()
    } catch {
        $status.Text = "Não foi possível iniciar: $($_.Exception.Message)"; $status.ForeColor = [Drawing.Color]::Salmon
        $log.AppendText("[ERRO] $($_.Exception.ToString())`r`n")
    }
})
$close.Add_Click({ $form.Close() })
[void]$form.ShowDialog()