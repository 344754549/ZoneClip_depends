[CmdletBinding()]
param(
    [ValidateSet('vulkan', 'cuda')]
    [string]$Backend = 'vulkan',
    [string]$WheelPath,
    [string]$ArchivePath,
    [string]$SigningClient = $env:ZONECLIP_SIGNING_CLIENT,
    [string]$OutputRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem

if ($env:OS -ne 'Windows_NT') { throw 'Nano Windows runtime packaging must run on Windows.' }
$Backend = $Backend.ToLowerInvariant()
if (($Backend -eq 'vulkan' -and $ArchivePath) -or ($Backend -eq 'cuda' -and $WheelPath)) {
    throw 'Use -WheelPath with Vulkan or -ArchivePath with CUDA.'
}

$version = '0.6.0'
$wheelName = 'transcribe_cpp_native-0.6.0-py3-none-win_amd64.whl'
$wheelUrl = 'https://files.pythonhosted.org/packages/c1/f5/ec28c26e2b922bf108620beff7526b222820f6ed9608ab3216de38f7cb8f/transcribe_cpp_native-0.6.0-py3-none-win_amd64.whl'
$wheelSha256 = '962831b15077339d2b2fbf3a70d8ade163e67941577f5ffbee3797e5a7d20d4f'
$wheelSize = 18283895L
$cudaArchiveName = 'asr-windows-x86_64-cohere-nano-0.6.0-d03d33448341.zip'
$cudaArchiveUrl = "https://media.zoneclip.ai/local-ai-runtime/windows-x86_64/$cudaArchiveName"
$cudaArchiveSha256 = 'd03d33448341443ee608cc25ba5eb5c5fe60f09bbf1d86ffc040ec018040e49f'
$cudaArchiveSize = 710691887L
$nativePrefix = 'transcribe_cpp_native/_native/'
$licensePrefix = "transcribe_cpp_native-$version.dist-info/licenses/"
$libraries = @(
    'ggml-base.dll',
    'ggml-cpu-alderlake.dll',
    'ggml-cpu-cannonlake.dll',
    'ggml-cpu-cascadelake.dll',
    'ggml-cpu-haswell.dll',
    'ggml-cpu-icelake.dll',
    'ggml-cpu-sandybridge.dll',
    'ggml-cpu-skylakex.dll',
    'ggml-cpu-sse42.dll',
    'ggml-cpu-x64.dll',
    'ggml-vulkan.dll',
    'ggml.dll',
    'transcribe.dll'
)
if ($Backend -eq 'cuda') {
    $libraries = @(
        'transcribe.dll',
        'ggml.dll',
        'ggml-base.dll',
        'ggml-cpu.dll',
        'ggml-cuda.dll',
        'cudart64_12.dll',
        'cublas64_12.dll',
        'cublasLt64_12.dll'
    )
}
$licenses = [ordered]@{
    'LICENSE' = 'LICENSE'
    'ggml/LICENSE' = 'LICENSE-ggml'
    'src/third_party/miniz/LICENSE' = 'LICENSE-miniz'
    'src/third_party/silero_vad/LICENSE' = 'LICENSE-silero_vad'
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Write-Json([string]$Path, $Value) {
    $json = ($Value | ConvertTo-Json -Depth 12).Replace("`r`n", "`n") + "`n"
    [IO.File]::WriteAllText($Path, $json, [Text.UTF8Encoding]::new($false))
}

function Get-FileRecord([string]$Root, [string]$RelativePath) {
    $path = Join-Path $Root $RelativePath
    return [ordered]@{
        path = $RelativePath.Replace('\', '/')
        sizeBytes = (Get-Item -LiteralPath $path).Length
        sha256 = Get-Sha256 $path
    }
}

function Copy-WheelEntry($Wheel, [string]$Name, [string]$Destination) {
    $entries = @($Wheel.Entries | Where-Object { $_.FullName -ceq $Name })
    if ($entries.Count -ne 1) { throw "Expected exactly one wheel entry: $Name" }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $Destination, $false)
}

function Publish-LocalFile([string]$Source, [string]$Destination) {
    if (Test-Path -LiteralPath $Destination) {
        if ((Get-Sha256 $Source) -cne (Get-Sha256 $Destination)) {
            throw "Refusing to overwrite an existing immutable artifact: $Destination"
        }
        return
    }
    [IO.File]::Move($Source, $Destination)
}

if (-not $OutputRoot) {
    $OutputRoot = Join-Path $PSScriptRoot '../release/local-ai-runtime/windows-x86_64'
}
$output = [IO.Path]::GetFullPath($OutputRoot)
[IO.Directory]::CreateDirectory($output) | Out-Null
$scratchRoot = $output.TrimEnd('\', '/')
$scratch = Join-Path $scratchRoot ('.staging-' + [Guid]::NewGuid().ToString('N'))
$stage = Join-Path $scratch 'runtime'
[IO.Directory]::CreateDirectory((Join-Path $stage 'licenses')) | Out-Null

try {
    if ($Backend -eq 'vulkan') {
        if (-not $WheelPath) {
            $WheelPath = Join-Path $scratch $wheelName
            Invoke-WebRequest -Uri $wheelUrl -OutFile $WheelPath -UseBasicParsing
        }
        $wheelFile = Get-Item -LiteralPath $WheelPath
        if ($wheelFile.Length -ne $wheelSize -or (Get-Sha256 $wheelFile.FullName) -cne $wheelSha256) {
            throw 'The Nano wheel does not match the pinned upstream size and SHA-256.'
        }
        $wheel = [IO.Compression.ZipFile]::OpenRead($wheelFile.FullName)
        try {
            $contractEntry = $wheel.GetEntry($nativePrefix + 'contract.json')
            if ($null -eq $contractEntry) { throw 'The Nano wheel is missing its native contract.' }
            $reader = [IO.StreamReader]::new($contractEntry.Open())
            try { $contract = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
            if ($contract.version -cne $version -or $contract.header_hash -cne 'bbf5386cbd965136' -or
                $contract.lane -cne 'cpu-vulkan' -or (@($contract.backends) -join ',') -cne 'vulkan,cpu') {
                throw 'The Nano wheel has an unexpected native ABI or backend contract.'
            }
            $actualLibraries = @($wheel.Entries | Where-Object {
                $_.FullName.StartsWith($nativePrefix, [StringComparison]::Ordinal) -and
                $_.FullName.EndsWith('.dll', [StringComparison]::OrdinalIgnoreCase)
            } | ForEach-Object { $_.FullName.Substring($nativePrefix.Length) } | Sort-Object)
            if (($actualLibraries -join ',') -cne (($libraries | Sort-Object) -join ',')) {
                throw 'The Nano wheel library inventory does not match the pinned package.'
            }
            foreach ($name in $libraries) {
                Copy-WheelEntry $wheel ($nativePrefix + $name) (Join-Path $stage $name)
            }
            foreach ($license in $licenses.GetEnumerator()) {
                Copy-WheelEntry $wheel ($licensePrefix + $license.Key) (Join-Path $stage ('licenses/' + $license.Value))
            }
        } finally { $wheel.Dispose() }

        $paths = @($libraries) + @($licenses.Values | ForEach-Object { 'licenses/' + $_ })
        $source = [ordered]@{
            package = 'transcribe-cpp-native'
            version = $version
            url = $wheelUrl
            sizeBytes = $wheelSize
            sha256 = $wheelSha256
            nativeContract = $contract
        }
    } else {
        if (-not $ArchivePath) {
            $ArchivePath = Join-Path $scratch $cudaArchiveName
            Invoke-WebRequest -Uri $cudaArchiveUrl -OutFile $ArchivePath -UseBasicParsing
        }
        $archiveFile = Get-Item -LiteralPath $ArchivePath
        if ($archiveFile.Length -ne $cudaArchiveSize -or (Get-Sha256 $archiveFile.FullName) -cne $cudaArchiveSha256) {
            throw 'The Nano CUDA archive does not match the pinned source size and SHA-256.'
        }
        $archive = [IO.Compression.ZipFile]::OpenRead($archiveFile.FullName)
        try {
            $entries = @($archive.Entries | Where-Object { $_.Name } | ForEach-Object {
                $path = $_.FullName.Replace('\', '/')
                while ($path.StartsWith('./', [StringComparison]::Ordinal)) { $path = $path.Substring(2) }
                [pscustomobject]@{ Path = $path; Entry = $_ }
            })
            $actualLibraries = @($entries | Where-Object {
                $_.Path.EndsWith('.dll', [StringComparison]::OrdinalIgnoreCase)
            } | ForEach-Object { $_.Path } | Sort-Object)
            if (($actualLibraries -join ',') -cne (($libraries | Sort-Object) -join ',')) {
                throw 'The Nano CUDA archive library inventory does not match the pinned package.'
            }
            $licenseEntries = @($entries | Where-Object { $_.Path.StartsWith('licenses/', [StringComparison]::Ordinal) })
            if ($licenseEntries.Count -eq 0) { throw 'The Nano CUDA archive is missing its licenses.' }
            $paths = @($libraries) + @($licenseEntries | ForEach-Object { $_.Path })
            foreach ($path in $paths) {
                $matchingEntries = @($entries | Where-Object { $_.Path -ceq $path })
                if ($matchingEntries.Count -ne 1) { throw "Expected exactly one CUDA archive entry: $path" }
                $destination = [IO.Path]::GetFullPath((Join-Path $stage $path))
                if (-not $destination.StartsWith($stage + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "CUDA archive entry escapes the staging directory: $path"
                }
                [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination)) | Out-Null
                [IO.Compression.ZipFileExtensions]::ExtractToFile($matchingEntries[0].Entry, $destination, $false)
            }
        } finally { $archive.Dispose() }
        $source = [ordered]@{
            package = 'zoneclip-cohere-nano-cuda'
            version = $version
            url = $cudaArchiveUrl
            sizeBytes = $cudaArchiveSize
            sha256 = $cudaArchiveSha256
        }
    }

    $signingArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PSScriptRoot 'sign-renderer-base-windows.ps1'), '-RootPath', $stage)
    if ($SigningClient) { $signingArguments += @('-SigningClient', $SigningClient) }
    & powershell.exe @signingArguments
    if ($LASTEXITCODE -ne 0) { throw 'Nano runtime signing or signature verification failed.' }

    [Array]::Sort($paths, [StringComparer]::Ordinal)
    $files = @($paths | ForEach-Object { Get-FileRecord $stage $_ })
    $sourceManifest = [ordered]@{
        schemaVersion = 1
        component = 'cohere-nano'
        version = $version
        platform = 'windows-x86_64'
        backend = $Backend
        fallbackBackend = 'cpu'
        source = $source
        files = $files
    }
    Write-Json (Join-Path $stage 'source-manifest.json') $sourceManifest
    $paths += 'source-manifest.json'
    [Array]::Sort($paths, [StringComparer]::Ordinal)
    $zipPath = Join-Path $scratch 'runtime.zip'
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($path in $paths) {
            $entry = $zip.CreateEntry($path, [IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = [DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
            $entry.ExternalAttributes = 0
            $sourceStream = [IO.File]::OpenRead((Join-Path $stage $path))
            $destination = $entry.Open()
            try { $sourceStream.CopyTo($destination) } finally { $destination.Dispose(); $sourceStream.Dispose() }
        }
    } finally { $zip.Dispose() }
    $archiveSha256 = Get-Sha256 $zipPath
    $archiveName = "asr-windows-x86_64-cohere-nano-$Backend-$version-$($archiveSha256.Substring(0, 12)).zip"
    $manifest = [ordered]@{
        schemaVersion = 1
        component = 'asr'
        model = 'cohere-transcribe-2-nano'
        version = $version
        platform = 'windows-x86_64'
        backend = $Backend
        archive = $archiveName
        objectKey = "windows-x86_64/$archiveName"
        sizeBytes = (Get-Item -LiteralPath $zipPath).Length
        sha256 = $archiveSha256
        source = $sourceManifest.source
        files = @($paths | ForEach-Object { Get-FileRecord $stage $_ })
    }
    $manifestName = [IO.Path]::ChangeExtension($archiveName, '.json')
    $manifestPath = Join-Path $scratch $manifestName
    Write-Json $manifestPath $manifest
    Publish-LocalFile $zipPath (Join-Path $output $archiveName)
    Publish-LocalFile $manifestPath (Join-Path $output $manifestName)
    Write-Output "Prepared immutable signed Nano $Backend runtime: $(Join-Path $output $archiveName)"
    Write-Output "Manifest: $(Join-Path $output $manifestName)"
    Write-Output "SHA-256: $archiveSha256; bytes: $($manifest.sizeBytes)"
} finally {
    $resolvedScratch = [IO.Path]::GetFullPath($scratch)
    if (-not $resolvedScratch.StartsWith($scratchRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to clean a Nano staging directory outside the output directory.'
    }
    Remove-Item -LiteralPath $resolvedScratch -Recurse -Force
}
