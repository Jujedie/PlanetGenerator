# Essai de sign_windows.ps1 avec un certificat jetable (CI Windows).
# Usage : powershell -File tools/release/test_sign_windows.ps1 <pgnative.windows.x86_64.dll>
param([Parameter(Mandatory = $true)][string]$Dll)
$ErrorActionPreference = "Stop"
$Dll = (Resolve-Path -LiteralPath $Dll).ProviderPath
$root = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid())
$dist = Join-Path $root "dist"
$bin = Join-Path $root "stage\addons\planet_generator\bin"
New-Item -ItemType Directory -Path $dist, $bin, (Join-Path $root "app") | Out-Null
$certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=Planet Generator CI test" `
    -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddDays(1)
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    Copy-Item $Dll $bin
    # N'importe quel fichier PE convient pour l'exécutable.
    Copy-Item $Dll (Join-Path $root "app\PlanetGenerator.exe")
    Copy-Item $Dll (Join-Path $root "app")
    Set-Content (Join-Path $root "app\LICENSE") "MIT"
    [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $root "stage"), (Join-Path $dist "planet-generator-addon-0.0.0.zip"))
    [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $root "app"), (Join-Path $dist "PlanetGenerator-0.0.0-windows-x86_64.zip"))

    & (Join-Path $PSScriptRoot "sign_windows.ps1") -Dist $dist -Thumbprint $certificate.Thumbprint

    $signed = 0
    foreach ($archive in Get-ChildItem $dist -Filter *.zip) {
        $out = Join-Path $root $archive.BaseName
        [IO.Compression.ZipFile]::ExtractToDirectory($archive.FullName, $out)
        foreach ($file in Get-ChildItem $out -Recurse -File -Include *.exe, *.dll) {
            if ((Get-AuthenticodeSignature $file.FullName).SignerCertificate.Thumbprint -ne $certificate.Thumbprint) {
                throw "$($file.FullName) n'est pas signé"
            }
            $signed++
        }
        $hash = (Get-FileHash $archive.FullName -Algorithm SHA256).Hash.ToLower()
        if (-not (Select-String -Path (Join-Path $dist "SHA256SUMS.txt") -SimpleMatch "$hash  $($archive.Name)" -Quiet)) {
            throw "Empreinte de $($archive.Name) absente de SHA256SUMS.txt"
        }
    }
    if ($signed -ne 3) { throw "$signed fichiers signés au lieu de 3" }
    if (-not (Test-Path (Join-Path $root "PlanetGenerator-0.0.0-windows-x86_64\LICENSE"))) { throw "LICENSE perdue" }
    Write-Host "SIGN_WINDOWS PASS"
} finally {
    Remove-Item "Cert:\CurrentUser\My\$($certificate.Thumbprint)" -DeleteKey
    Remove-Item $root -Recurse -Force
}
