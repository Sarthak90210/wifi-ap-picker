# Rebuilds WifiPicker.exe (icons first). Run:  powershell -ExecutionPolicy Bypass -File build.ps1
Push-Location $PSScriptRoot
try {
    powershell -NoProfile -ExecutionPolicy Bypass -File .\make-icons.ps1
    & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /optimize+ /platform:anycpu /codepage:65001 `
        /win32icon:app.ico /resource:app.ico,WifiPicker.app.ico /resource:locked.ico,WifiPicker.locked.ico `
        /out:WifiPicker.exe /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Core.dll WifiPicker.cs
    if ($LASTEXITCODE -eq 0) { "Built WifiPicker.exe" } else { "Build failed"; exit 1 }
}
finally { Pop-Location }
