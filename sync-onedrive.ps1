# ==========================================
# AUTOMATIC FILE SYNCHRONIZATION
# Excludes .git directories
# ==========================================

# Source directory
$Source = "C:\VMs\repos\opensource-systems-engineering"

# Destination directory
$Destination = "K:\My Drive\opensource-systems-engineering"

# Verify source exists
if (-not (Test-Path $Source)) {
    Write-Host "ERROR: Source folder not found."
    exit 1
}

# Synchronization function
function Start-Sync {

    if (-not (Test-Path "K:\")) {
        Write-Host "ERROR: Destination drive K: unavailable."
        return
    }

    Write-Host "`n[$(Get-Date)] Starting synchronization..."

    # Copy everything except .git directories
    robocopy "$Source" "$Destination" /E /R:2 /W:2 /XJ /XD ".git"

    if ($LASTEXITCODE -ge 8) {
        Write-Host "ERROR: Synchronization failed."
    }
    else {
        Write-Host "[$(Get-Date)] Synchronization completed."
    }
}

# Create filesystem watcher
$Watcher = New-Object System.IO.FileSystemWatcher

$Watcher.Path = $Source
$Watcher.Filter = "*"
$Watcher.IncludeSubdirectories = $true

$Watcher.NotifyFilter = [System.IO.NotifyFilters]::FileName -bor
                        [System.IO.NotifyFilters]::DirectoryName -bor
                        [System.IO.NotifyFilters]::LastWrite

# Monitor changes
$Events = @("Created", "Changed", "Deleted", "Renamed")

foreach ($EventName in $Events) {
    Register-ObjectEvent -InputObject $Watcher `
                         -EventName $EventName `
                         -SourceIdentifier "RepoSync_$EventName" | Out-Null
}

$Watcher.EnableRaisingEvents = $true

Write-Host "========================================="
Write-Host "Automatic synchronization ACTIVE"
Write-Host "Source: $Source"
Write-Host "Destination: $Destination"
Write-Host "Excluded: .git"
Write-Host "Press CTRL+C to stop."
Write-Host "========================================="

try {

    # Initial synchronization
    Start-Sync

    # Continuously monitor changes
    while ($true) {

        $Event = Wait-Event -Timeout 5

        if ($null -ne $Event) {

            Remove-Event -EventIdentifier $Event.EventIdentifier

            # Wait for changes to settle
            do {
                $NextEvent = Wait-Event -Timeout 2

                if ($null -ne $NextEvent) {
                    Remove-Event -EventIdentifier $NextEvent.EventIdentifier
                }

            } while ($null -ne $NextEvent)

            Start-Sync
        }
    }
}
finally {

    foreach ($EventNameame in $Events) {
        Unregister-Event -SourceIdentifier "RepoSync_$EventName" `
                         -ErrorAction SilentlyContinue
    }

    $Watcher.Dispose()
}