#requires -Version 7.0
# Benchmark the committed tree without using the installed profile or touching its build outputs.
param([ValidateRange(1,100)][int]$Repeat=10)
$ErrorActionPreference='Stop'
$root=Join-Path ([IO.Path]::GetTempPath()) ("mydrive-timing-"+[guid]::NewGuid().ToString('N'))
$src=New-Item -ItemType Directory -Path (Join-Path $root 'source') -Force
$report=Join-Path $root 'measurements.csv'
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    $sha=git rev-parse HEAD
    git archive --format=tar "--output=$root/source.tar" HEAD tests Windows
    if ($LASTEXITCODE) { throw 'Cannot archive committed sources' }
    tar -xf "$root/source.tar" -C $src.FullName
    if ($LASTEXITCODE) { throw 'Cannot unpack sources' }
    Set-Location -LiteralPath $src.FullName
    $suites=@("BlipLinkChecks","TrayClickChecks","BlipTrustChecks","service-cache")
    $executables=@{}
    foreach ($suite in $suites) {
        $output=Join-Path $root $suite
        dotnet build "tests/$suite" --nologo -c Release -o $output > "$root/$suite-build.log"
        if ($LASTEXITCODE) { throw "Build failed for $suite. See $root" }
        $exe=if ($suite -eq 'service-cache') {'mydrive-core.exe'} else {"$suite.exe"}
        $executables[$suite]=(Get-Item -LiteralPath (Join-Path $output $exe)).FullName
    }
    # No repeated project evaluation. Every test process still gets fresh state.
    for ($round=1;$round -le $Repeat;$round++) {
        foreach ($suite in $suites) {
            $name="$suite-$round"
            $launch=@{FilePath=$executables[$suite];WindowStyle='Hidden';PassThru=$true
                RedirectStandardOutput="$root/$name.log";RedirectStandardError="$root/$name.err"}
            if ($suite -eq 'BlipLinkChecks') { $launch.ArgumentList='"'+$root+'\links-'+$round+'"' }
            if ($suite -eq 'service-cache') { $launch.ArgumentList='--test' }
            $clock=[Diagnostics.Stopwatch]::StartNew()
            $child=Start-Process @launch
            $peak=0L
            $cpu=0.0
            try {
                while (!$child.WaitForExit(20)) {
                    if ($clock.Elapsed.TotalSeconds -gt 90) { $child.Kill();throw "$name timed out" }
                    $child.Refresh()
                    if (!$child.HasExited) {
                        $peak=[math]::Max($peak,[long]$child.PeakWorkingSet64)
                        $cpu=$child.TotalProcessorTime.TotalMilliseconds
                    }
                }
                [pscustomobject]@{commit=$sha;suite=$suite;round=$round;elapsed_ms=$clock.ElapsedMilliseconds
                    sampled_cpu_ms=$cpu;sampled_peak_bytes=$peak;exit_code=$child.ExitCode} |
                    Export-Csv -Path $report -Append
                if ($child.ExitCode) { throw "$name failed. See $root" }
            } finally { $child.Dispose() }
        }
    }
    Write-Output "Results in $report"
} finally { Pop-Location }
