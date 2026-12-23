<#
.SYNOPSIS
Signe les fichiers Windows d'une release avec un certificat du magasin Windows.

.DESCRIPTION
Ouvre les archives Windows et add-on du dossier, signe PlanetGenerator.exe et
pgnative.windows.x86_64.dll (Authenticode, SHA-256, horodatage), les remet dans
les archives puis recalcule SHA256SUMS.txt. Aucun SDK à installer : la commande
Set-AuthenticodeSignature est fournie avec Windows.

.EXAMPLE
.\tools\release\sign_windows.ps1 -Dist C:\release -Thumbprint 0123ABCD...

Certificats de signature disponibles :
Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert
#>
param(
    [Parameter(Mandatory = $true)][string]$Dist,
    [Parameter(Mandatory = $true)][string]$Thumbprint,
    [string]$TimestampServer = "http://timestamp.digicert.com"
)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$Dist = (Resolve-Path -LiteralPath $Dist).ProviderPath
$certificate = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert |
    Where-Object { $_.Thumbprint -eq $Thumbprint -and $_.HasPrivateKey }
if (-not $certificate) { throw "Aucun certificat de signature $Thumbprint avec sa clé privée dans Cert:\CurrentUser\My" }

$archives = @(Get-ChildItem -LiteralPath $Dist -Filter "*.zip" |
    Where-Object { $_.Name -like "PlanetGenerator-*-windows-x86_64.zip" -or $_.Name -like "planet-generator-addon-*.zip" })
if (-not $archives) { throw "Aucune archive Windows ou add-on dans $Dist" }

$work = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
try {
    foreach ($archive in $archives) {
        # Travail sur une copie : un échec laisse l'archive d'origine intacte.
        $copy = Join-Path $work $archive.Name
        Copy-Item -LiteralPath $archive.FullName -Destination $copy
        $zip = [IO.Compression.ZipFile]::Open($copy, "Update")
        try {
            $entries = @($zip.Entries | Where-Object { $_.Name -in "PlanetGenerator.exe", "pgnative.windows.x86_64.dll" })
            if (-not $entries) { throw "Rien à signer dans $($archive.Name)" }
            foreach ($entry in $entries) {
                $entryPath = $entry.FullName
                $file = Join-Path $work $entry.Name
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $file, $true)
                Set-AuthenticodeSignature -FilePath $file -Certificate $certificate -HashAlgorithm SHA256 `
                    -TimestampServer $TimestampServer | Out-Null
                # Un certificat créé soi-même n'est pas reconnu par Windows : le
                # statut n'est alors pas « Valid », mais la signature est là.
                $signature = Get-AuthenticodeSignature -FilePath $file
                if ($signature.SignerCertificate.Thumbprint -ne $certificate.Thumbprint -or -not $signature.TimeStamperCertificate) {
                    throw "Signature ou horodatage absent de $entryPath : $($signature.StatusMessage)"
                }
                $entry.Delete()
                [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file, $entryPath) | Out-Null
                Write-Host "$($archive.Name) : $entryPath signé ($($signature.Status))"
            }
        } finally { $zip.Dispose() }
    }
    foreach ($archive in $archives) {
        Copy-Item -LiteralPath (Join-Path $work $archive.Name) -Destination $archive.FullName -Force
    }
} finally { Remove-Item -LiteralPath $work -Recurse -Force }

# Même format que sha256sum : empreinte, deux espaces, nom, fin de ligne LF.
$sums = Get-ChildItem -LiteralPath $Dist -File | Where-Object { $_.Name -ne "SHA256SUMS.txt" } | Sort-Object Name |
    ForEach-Object { "{0}  {1}`n" -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower(), $_.Name }
[IO.File]::WriteAllText((Join-Path $Dist "SHA256SUMS.txt"), (-join $sums))
