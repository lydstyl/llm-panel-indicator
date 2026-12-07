# fix-tray-session.ps1 — tue l'instance orpheline (session 0) et relance le tray dans la
# session interactive de l'utilisateur via une tache planifiee ponctuelle (principal = user courant).
$ErrorActionPreference = 'SilentlyContinue'

function Show-Tray {
    param($tag)
    Write-Output ('### ' + $tag)
    # filtre serré '*llm-tray.ps1*' : sans le .ps1, le chemin ...\llm-tray\ de CE script
    # matche aussi et le kill se suicide (vécu 07/12/2026)
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*llm-tray.ps1*' } |
        ForEach-Object { Write-Output ('  PID=' + $_.ProcessId + ' Session=' + $_.SessionId) }
}

$exp = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Select-Object -First 1
Write-Output ('### session interactive (explorer) = ' + $exp.SessionId)
Show-Tray 'avant'

# 1) tuer les instances orphelines
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*llm-tray.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Output ('  tue PID=' + $_.ProcessId) }
Start-Sleep -Seconds 2

# 2) relance via tache planifiee : le Scheduler la lance dans la session de l'utilisateur
$tr = 'wscript.exe C:\Users\Gabriel\llm-tray\llm-tray.vbs'
$out = & schtasks.exe /create /f /tn LlmTrayFix /tr $tr /sc once /st 23:59 2>&1
Write-Output ('### create: ' + ($out -join ' '))
$out = & schtasks.exe /run /tn LlmTrayFix 2>&1
Write-Output ('### run: ' + ($out -join ' '))
Start-Sleep -Seconds 6
Show-Tray 'apres'
$out = & schtasks.exe /delete /f /tn LlmTrayFix 2>&1
Write-Output ('### cleanup: ' + ($out -join ' '))

Write-Output '### log tail:'
Get-Content (Join-Path $env:LOCALAPPDATA 'llm-tray\tray.log') -Tail 3