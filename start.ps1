# Starts Fuelo with Docker Compose. See startup.md.
#   -Demo    separate demo database with sample logins and data
#   -Fresh   with -Demo: delete the demo database and load sample data again
#   -Stop    stop the app (data is kept)
param(
    [switch]$Demo,
    [switch]$Fresh,
    [switch]$Stop
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

$api = 'http://localhost:8000/api'
$app = 'http://localhost:5173'

function Invoke-Compose {
    $composeArgs = @('compose', '-p', $project) + $files + $args
    & docker @composeArgs
    if ($LASTEXITCODE -ne 0) { throw "Docker Compose failed: $args" }
}

function Invoke-Api($Method, $Path, $Body, $Token) {
    $request = @{ Method = $Method; Uri = "$api$Path"; ContentType = 'application/json' }
    if ($Body) { $request.Body = $Body | ConvertTo-Json -Depth 5 }
    if ($Token) { $request.Headers = @{ Authorization = "Bearer $Token" } }
    Invoke-RestMethod @request
}

function New-Secret { [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N') }

function Add-DemoData {
    $owner = @{ phone = '0000000001'; password = 'FueloDemo-Owner-26!' }
    $team = @(
        @{ name = 'Demo Manager'; role = 'manager'; phone = '0000000002'; password = 'FueloDemo-Manager-26!' }
        @{ name = 'Demo Attendant'; role = 'attendant'; phone = '0000000003'; password = 'FueloDemo-Attendant-26!' }
    )

    try {
        Invoke-Api Post '/auth/login' $owner | Out-Null
        Write-Host 'Demo data already exists. Use -Fresh to reset it.'
        return
    } catch {
        if ([int]$_.Exception.Response.StatusCode -ne 401) { throw }
    }

    Write-Host 'Creating demo logins and sample data...'
    $ownerToken = (Invoke-Api Post '/auth/signup' ($owner + @{
                businessName = 'Fuelo Demo Fuel Station'; name = 'Demo Owner'; verticalType = 'fuel'
            })).token

    foreach ($member in $team) {
        Invoke-Api Post '/members/invite' @{ name = $member.name; role = $member.role; phone = $member.phone } $ownerToken | Out-Null
        # Without WhatsApp the invite link only exists in the demo message queue.
        $sql = "SELECT body FROM message_jobs WHERE to_phone = '+91$($member.phone)' ORDER BY created_at DESC LIMIT 1;"
        $message = ($sql | & docker compose -p $project @files exec -T postgres psql -U fuelo -d fuelo -X -A -t) -join ' '
        if ($message -notmatch '/invite/([A-Za-z0-9._-]+[a-f0-9])') { throw "Invite link not found for $($member.name)." }
        Invoke-Api Post '/auth/accept-invite' @{ token = $Matches[1]; password = $member.password } | Out-Null
    }

    Invoke-Api Post '/inventory' @{ itemType = 'Diesel'; unit = 'litres'; currentStock = 5000; pricePerUnit = 100 } $ownerToken | Out-Null
    Invoke-Api Post '/inventory' @{ itemType = 'Petrol'; unit = 'litres'; currentStock = 3000; pricePerUnit = 105 } $ownerToken | Out-Null

    $attendantToken = (Invoke-Api Post '/auth/login' @{ phone = $team[1].phone; password = $team[1].password }).token
    $sales = @(
        @{ token = $ownerToken; customerName = 'Ravi Kumar'; customerPhone = '+910000000011'; itemType = 'Petrol'; quantity = 5; amount = 525; paymentMode = 'cash' }
        @{ token = $ownerToken; customerName = 'Demo Fleet'; customerPhone = '+910000000004'; itemType = 'Diesel'; quantity = 40; amount = 4000; paymentMode = 'credit' }
        @{ token = $attendantToken; customerName = 'Sunita Devi'; customerPhone = '+910000000012'; itemType = 'Petrol'; quantity = 2; amount = 210; paymentMode = 'upi' }
        @{ token = $attendantToken; customerName = 'Imran Khan'; customerPhone = '+910000000013'; itemType = 'Diesel'; quantity = 10; amount = 1000; paymentMode = 'cash' }
    )
    foreach ($sale in $sales) {
        $token = $sale.token
        $sale.Remove('token')
        $sale.unit = 'litres'
        Invoke-Api Post '/transactions' $sale $token | Out-Null
    }
}

& cmd /c 'docker info >nul 2>&1'
if ($LASTEXITCODE -ne 0) { throw 'Docker is not running. Open Docker Desktop, wait until it is running, then try again.' }

if ($Fresh -and -not $Demo) { throw '-Fresh only works with -Demo.' }

function Stop-Project($Name) {
    $ids = & docker ps -q --filter "label=com.docker.compose.project=$Name"
    if ($ids) { & docker stop $ids | Out-Null }
}

if ($Stop) {
    Stop-Project 'fuelo'
    Stop-Project 'fuelo-demo'
    Write-Host 'Fuelo stopped. Data is kept.'
    return
}

if ($Demo) {
    $project = 'fuelo-demo'
    $other = 'fuelo'
    $envFile = '.env.demo'
    $files = @('--env-file', $envFile, '-f', 'docker-compose.yml', '-f', 'docker-compose.demo.yml')
} else {
    $project = 'fuelo'
    $other = 'fuelo-demo'
    $envFile = '.env'
    $files = @('-f', 'docker-compose.yml')
}

# docker-compose.yml needs a database password and a JWT secret.
if (-not (Test-Path -LiteralPath $envFile)) {
    $volumes = & docker volume ls --format '{{.Name}}'
    if (-not $Demo -and $volumes -contains 'fuelo_fuelo-postgres') {
        throw 'A Fuelo database already exists but .env is missing. Create .env from .env.example with the old FUELO_POSTGRES_PASSWORD, or use -Demo.'
    }
    @(
        "FUELO_POSTGRES_PASSWORD=$(New-Secret)"
        "JWT_SECRET=$(New-Secret)"
        "CORS_ORIGINS=$app"
        "PUBLIC_APP_URL=$app"
        "VITE_API_BASE_URL=$api"
    ) | Set-Content -LiteralPath $envFile -Encoding ascii
    Write-Host "Created $envFile"
}

# Demo and normal mode share ports 5173 and 8000, so only one can run.
Stop-Project $other
if ($Fresh) { Invoke-Compose down --volumes }

Invoke-Compose up -d --build --wait

if ($Demo) { Add-DemoData }

Write-Host ''
Write-Host "Fuelo is running: $app/login" -ForegroundColor Green
Write-Host 'Stop it with: powershell -ExecutionPolicy Bypass -File .\start.ps1 -Stop'
