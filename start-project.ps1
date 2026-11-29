$ErrorActionPreference = 'Stop'

$projectRoot = $PSScriptRoot
$python = Join-Path $projectRoot '.venv\Scripts\python.exe'
$androidDirectory = Join-Path $projectRoot 'android'
$apk = Join-Path $androidDirectory 'app\build\outputs\apk\debug\app-debug.apk'
$webUrl = 'http://127.0.0.1:8000/'

if (-not (Test-Path $python)) {
    $pythonLauncher = Get-Command py -ErrorAction SilentlyContinue
    if ($pythonLauncher) {
        & $pythonLauncher.Source -3.12 -m venv (Join-Path $projectRoot '.venv')
    } else {
        $pythonCommand = Get-Command python -ErrorAction Stop
        & $pythonCommand.Source -m venv (Join-Path $projectRoot '.venv')
    }
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not create .venv. Install Python 3.12 and retry.'
    }
}

$requirements = Join-Path $projectRoot 'requirements.txt'
$dependenciesAvailable = $true
& $python -c "import fastapi, uvicorn, sqlalchemy, dotenv, psycopg"
if ($LASTEXITCODE -ne 0) {
    $dependenciesAvailable = $false
}
if (-not $dependenciesAvailable) {
    & $python -m pip install -r $requirements
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not install dependencies from requirements.txt.'
    }
}

$environmentFile = Join-Path $projectRoot '.env'
if (-not (Test-Path $environmentFile)) {
    Copy-Item (Join-Path $projectRoot '.env.example') $environmentFile
    Write-Output 'Created .env from .env.example.'
}

$androidSdk = $env:ANDROID_HOME
if ([string]::IsNullOrWhiteSpace($androidSdk)) {
    $androidSdk = $env:ANDROID_SDK_ROOT
}
if ([string]::IsNullOrWhiteSpace($androidSdk)) {
    $androidSdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
}
$adb = Join-Path $androidSdk 'platform-tools\adb.exe'
$emulator = Join-Path $androidSdk 'emulator\emulator.exe'
if (-not (Test-Path $adb)) {
    throw "ADB not found: $adb. Install Android SDK Platform-Tools."
}
if (-not (Test-Path $emulator)) {
    throw "Android Emulator not found: $emulator. Install Android Emulator."
}

$env:ANDROID_HOME = $androidSdk
$env:ANDROID_SDK_ROOT = $androidSdk
$adbOutput = & $adb devices
$emulatorLine = $adbOutput | Where-Object { $_ -match '^emulator-\d+\s+' } | Select-Object -First 1
$avdName = $null
if (-not $emulatorLine) {
    $availableAvds = @(& $emulator -list-avds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($LASTEXITCODE -ne 0 -or $availableAvds.Count -eq 0) {
        throw 'No Android virtual device found. Create an AVD in Android Studio Device Manager.'
    }
    if ($availableAvds -contains 'PythonTestLab_API_35') {
        $avdName = 'PythonTestLab_API_35'
    } else {
        $avdName = $availableAvds[0]
    }
    Start-Process -FilePath $emulator -ArgumentList @('-avd', $avdName) | Out-Null
    Write-Output "Started Android emulator $avdName."
}

$gradleWrapper = Join-Path $androidDirectory 'gradlew.bat'
Push-Location $androidDirectory
try {
    & $gradleWrapper assembleDebug
    if ($LASTEXITCODE -ne 0) {
        throw 'Android app build failed.'
    }
} finally {
    Pop-Location
}

$serial = $null
$bootComplete = ''
for ($attempt = 0; $attempt -lt 120; $attempt++) {
    $adbOutput = & $adb devices
    $emulatorLine = $adbOutput | Where-Object { $_ -match '^emulator-\d+\s+device$' } | Select-Object -First 1
    if ($emulatorLine) {
        $serial = ($emulatorLine -split '\s+')[0]
        $bootComplete = & $adb -s $serial shell getprop sys.boot_completed 2>$null
        if ($bootComplete -match '1') {
            break
        }
    } else {
        $serial = $null
        $bootComplete = ''
    }
    Start-Sleep -Seconds 2
}
if (-not $serial -or $bootComplete -notmatch '1') {
    throw 'Android emulator did not finish booting within four minutes.'
}

$webAlreadyRunning = $false
try {
    $response = Invoke-WebRequest -UseBasicParsing -Uri $webUrl -TimeoutSec 3
    $webAlreadyRunning = [int]$response.StatusCode -eq 200
} catch {
    $webAlreadyRunning = $false
}

$serverProcess = $null
if (-not $webAlreadyRunning) {
    $logDirectory = Join-Path $env:TEMP 'python-test-lab'
    New-Item -ItemType Directory -Force -Path $logDirectory | Out-Null
    $stdoutLog = Join-Path $logDirectory 'uvicorn.log'
    $stderrLog = Join-Path $logDirectory 'uvicorn-error.log'
    $serverProcess = Start-Process `
        -FilePath $python `
        -ArgumentList @('-m', 'uvicorn', 'main:app', '--host', '127.0.0.1', '--port', '8000') `
        -WorkingDirectory $projectRoot `
        -RedirectStandardOutput $stdoutLog `
        -RedirectStandardError $stderrLog `
        -PassThru `
        -WindowStyle Hidden

    $webReady = $false
    for ($attempt = 0; $attempt -lt 180; $attempt++) {
        if ($serverProcess.HasExited) {
            $errorOutput = if (Test-Path $stderrLog) { Get-Content $stderrLog -Raw } else { '' }
            throw "Web server exited with an error. Log: $stderrLog`n$errorOutput"
        }
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $webUrl -TimeoutSec 2
            if ([int]$response.StatusCode -eq 200) {
                $webReady = $true
                break
            }
        } catch {
            Start-Sleep -Seconds 1
        }
    }
    if (-not $webReady) {
        throw "Web server did not respond within three minutes. Check log: $stderrLog"
    }
    Write-Output "Started web server, PID $($serverProcess.Id). Logs: $logDirectory"
} else {
    Write-Output 'A web server is already responding on port 8000; reusing it.'
}

& $adb -s $serial install -r $apk
if ($LASTEXITCODE -ne 0) {
    throw "Could not install APK on $serial."
}
& $adb -s $serial shell monkey -p ru.testplatform.app 1
if ($LASTEXITCODE -ne 0) {
    throw 'Could not launch the app on the Android emulator.'
}

Start-Process $webUrl
Write-Output "Ready: web app at $webUrl; Android app launched on $serial."
