<#
.SYNOPSIS
    ASCOM Alpaca driver for the Pegasus Astro Uranus Meteo Sensor, so NINA (or any ASCOM program)
    can read it.

.DESCRIPTION
    Plug the Uranus into this PC's USB port and run this script. It finds the sensor by its USB ID
    (VID 03EB, PID 204A), reads it every few seconds and serves the readings as two ASCOM Alpaca
    devices on this PC only (http://127.0.0.1:11111):

      - "Uranus Meteo" (Observing Conditions, NINA's Weather tab): temperature, humidity, dew point,
        pressure at the site, sky temperature, cloud cover, sky quality and sky brightness.
      - "Uranus Meteo gauges" (Switch, NINA's Switch tab): every other value the sensor reports, as
        read-only gauges: GPS, sea-level pressure, altitude, raw sky-quality counts, moon, sun,
        power and the sensor's own settings.

    A line of readings about every minute goes into a file per night (folder UranusReadings). The Charts
    page (http://127.0.0.1:11111/setup/charts, linked on the settings page) draws them.

    NINA finds both by itself (Alpaca discovery). The ASCOM Chooser on the same PC can also add
    them as ordinary ASCOM drivers for other programs.

    Settings: "Uranus settings" in the Start menu, or NINA's gear button. Only there can the sensor's
    own settings be changed (clear-sky level and corrections). The driver never resets the sensor or
    changes its GPS or memory. The one thing it starts by itself is a sky-quality measurement (every 5 minutes
    by default); the sensor's display goes dark while it measures.

    -Install puts a shortcut in your Startup folder (no admin rights needed) so the driver starts,
    with no window, each time you sign in. Started that way, it is watched: if it ever stops by
    itself, it is started again. -Uninstall removes the shortcut and stops the driver. Each status
    change is written to UranusAlpaca.log in this folder. Runs on the Windows PowerShell 5.1 built
    into Windows.

.PARAMETER Install
    Put the "Uranus Alpaca driver" shortcut in your Startup folder and "Uranus settings" in your Start
    menu, and start the driver now. Options you add are saved: -Port and -StaleSeconds in the shortcut,
    the others as if you had set them on the settings page.

.PARAMETER Uninstall
    Remove both shortcuts and stop the driver. The settings and the log files stay.

.PARAMETER Stop
    Stop the running driver (the shortcut stays).

.PARAMETER ComPort
    (This and the next options can be changed on the settings page. What was saved there wins.)
    Use only the Uranus on this COM port (e.g. COM5): for more than one Uranus on this PC. The port is
    never opened while something else is on it.

.PARAMETER Port
    The Alpaca port on this PC. Default 11111.

.PARAMETER PollSeconds
    How often the sensor is read. Default 5.

.PARAMETER SkyQualityMinutes
    How often a sky-quality measurement is started. Default 5. 0 = never: sky quality and sky
    brightness then have a value only for StaleSeconds after a measurement started some other way.

.PARAMETER StaleSeconds
    A reading older than this is no longer served: weather readings then have no value, gauges
    read -9999. Default 60. Never less than twice PollSeconds + 5. Sky quality may be up to
    SkyQualityMinutes older.

.PARAMETER Units
    Units of the gauges (NINA's Switch tab): Metric = deg C, hPa and m (default); Imperial = deg F,
    inHg and ft.
    The weather device always gives metric values: ASCOM asks for them and NINA labels them deg C.

.PARAMETER GpsPort
    The port where programs on this PC can get the sensor's GPS position, in the way of the open-source
    gpsd service: NINA's GNSS source "GPSD" (host 127.0.0.1, port 2947). 0 = off.

.PARAMETER Watch
    Used by the shortcut: runs the driver in a second process and starts it again if it stops by
    itself or hangs.

.PARAMETER Restarted
    Used by the watcher: this driver replaces one that stopped, so programs that were connected to
    it stay connected.

.PARAMETER HangSeconds
    Used by the tests: the watcher ends a driver that has shown no sign of life for this long.

.PARAMETER StartupFolder
    Used by the tests: where -Install and -Uninstall put both shortcuts.

.PARAMETER DeviceTcp
    Used by the tests: "127.0.0.1:port" of a stand-in sensor instead of the real one.

.PARAMETER LogPath
    Used by the tests: where to write the log.

.PARAMETER InstanceName
    Used by the tests: keeps a test driver apart from an installed one.
#>
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Stop,
    [switch]$Watch,
    [switch]$Restarted,
    [ValidateRange(5, 3600)][int]$HangSeconds = 90,
    [ValidateRange(1, 65535)][int]$Port = 11111,
    [ValidatePattern('^$|^COM\d+$')][string]$ComPort = '',
    [ValidateRange(1, 3600)][int]$PollSeconds = 5,
    [ValidateRange(0, 1440)][int]$SkyQualityMinutes = 5,
    [ValidateRange(10, 86400)][int]$StaleSeconds = 60,
    [ValidateRange(0, 65535)][int]$GpsPort = 2947,
    [ValidateSet('Metric', 'Imperial')][string]$Units = 'Metric',
    [string]$StartupFolder = '',
    [string]$DeviceTcp = '',
    [string]$LogPath = '',
    [ValidatePattern('^[A-Za-z0-9_-]+$')][string]$InstanceName = 'UranusAlpaca'
)

# This file is plain ASCII on purpose: Windows PowerShell 5.1 misreads non-ASCII characters in
# script files saved without a byte-order mark.

$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$DriverVersion = '1.5.1'
$UsbId = 'VID_03EB&PID_204A'
$DiscoveryPort = 32227
$NoValue = -9999.0      # what a gauge reads when there is no current reading (see Invoke-SwitchMethod)
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
function Get-Now { return $Clock.Elapsed.TotalSeconds }   # seconds; unlike the PC's clock it never jumps
$OcUniqueId = '6f1e2b3c-8a41-4d7e-9c55-0b2a7d1e4f01'
$SwUniqueId = '6f1e2b3c-8a41-4d7e-9c55-0b2a7d1e4f02'

# ---------------------------------------------------------------- reply parsing (pure functions)

# Field order of each reply, from Pegasus's "Uranus Meteo Sensor Command Protocol" v1.2, checked
# against a real sensor (firmware 1.5). Fields the sensor sends beyond the document get "Field" names.
$FieldMap = @{
    'MA' = @('Temperature', 'Humidity', 'DewPoint', 'StationPressure', 'SeaLevelPressure', 'Altitude',
        'SkyTemperature', 'IrSensorTemperature', 'PowerSource', 'Voltage')
    'CI' = @('TempDifference', 'CloudIndex', 'CiSkyTemperature', 'CiAmbientTemperature', 'Emissivity')
    'SQ' = @('SkyQuality', 'Nelm', 'RawFull', 'RawVisual', 'RawInfrared', 'Lux')
    'GP' = @('GpsFix', 'GpsTime', 'GpsTimezone', 'Latitude', 'Longitude', 'Satellites', 'GpsField7',
        'GpsField8', 'GpsField9')
    'MP' = @('MoonPhase', 'MoonType', 'MoonVisibility', 'MoonField4', 'MoonField5')
    'AS' = @('Sunrise', 'Sunset', 'AsMoonPhase')
    'CF' = @('SetUnits', 'SetNmeaRj12', 'SetOledWhilePolled', 'SetNmeaUsb', 'SetSleepMinutes',
        'SetSqmOffset', 'SetTimezone', 'SetCloudClearLimit', 'SetUnityTimezoneId', 'SetTemperatureOffset',
        'SetHumidityOffset', 'SetTimezoneMinutes')
    'MN' = @('MemoryRecords', 'MemoryLastRecord')
    'MV' = @('Firmware')
}
# Settings the sensor sends in hundredths (document: CA, "1 degree = 100"; manual: sky-quality offset).
$FieldScale = @{ 'SetTemperatureOffset' = 0.01; 'SetSqmOffset' = 0.01 }
$ClockSetSince = 1577836800   # 2020-01-01: an earlier GPS time means the GPS hasn't set the clock yet

function Get-ReplyPrefix {
    param([string]$Command)
    if ($Command -eq 'MA' -or $Command -eq 'M#') { return 'MS_OK' }
    return $Command.Substring(0, 2)
}

function ConvertFrom-UranusReply {
    # One reply line -> hashtable of named numbers. $null if the line isn't this command's reply.
    param([string]$Command, [string]$Line)
    if ($null -eq $Line) { return $null }
    $prefix = (Get-ReplyPrefix $Command) + ':'
    if (-not $Line.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $null }
    $parts = $Line.Substring($prefix.Length).Trim().Split(':')
    $names = $FieldMap[$Command]
    if (-not $names) { return $null }
    $result = @{}
    for ($i = 0; $i -lt $names.Count -and $i -lt $parts.Count; $i++) {
        $d = 0.0
        if ([double]::TryParse($parts[$i], [System.Globalization.NumberStyles]::Float, $Inv, [ref]$d) -and -not [double]::IsNaN($d) -and -not [double]::IsInfinity($d)) {
            if ($FieldScale.ContainsKey($names[$i])) { $d = [math]::Round($d * $FieldScale[$names[$i]], 6) }
            $result[$names[$i]] = $d
        }
    }
    if ($result.Count -eq 0) { return $null }
    if ($Command -eq 'SQ') {
        # All zeros = no sky-quality measurement since the sensor started.
        $zero = $true
        foreach ($k in 'SkyQuality', 'RawFull', 'RawVisual', 'RawInfrared', 'Lux') {
            if ($result.ContainsKey($k) -and $result[$k] -ne 0) { $zero = $false }
        }
        if ($zero) { return @{} }
    }
    # The document gives pressure as 300 to 1250 hPa: outside that, the sensor hasn't measured yet.
    if ($Command -eq 'MA' -and $result.ContainsKey('StationPressure') -and ($result['StationPressure'] -lt 300 -or $result['StationPressure'] -gt 1250)) { return $null }
    # Before the GPS has a position the sensor sends zeros. They are not readings: leave them out.
    if ($Command -eq 'GP') {
        if ($result['Latitude'] -eq 0 -and $result['Longitude'] -eq 0) { $result.Remove('Latitude'); $result.Remove('Longitude') }
        if ($result.ContainsKey('GpsTime') -and $result['GpsTime'] -lt $ClockSetSince) { $result.Remove('GpsTime') }
    }
    if ($Command -eq 'AS' -and $result['Sunrise'] -eq 0 -and $result['Sunset'] -eq 0) { return @{} }
    return $result
}

function Get-SunAltitude {
    # Height of the sun in degrees (below the horizon = negative), good to about 0.1 degree.
    param([double]$Latitude, [double]$Longitude, [double]$UnixTime)
    $rad = [math]::PI / 180
    $n = $UnixTime / 86400 + 2440587.5 - 2451545.0
    $g = (357.528 + 0.9856003 * $n) * $rad
    $lam = (280.460 + 0.9856474 * $n + 1.915 * [math]::Sin($g) + 0.020 * [math]::Sin(2 * $g)) * $rad
    $eps = (23.439 - 0.0000004 * $n) * $rad
    $ra = [math]::Atan2([math]::Cos($eps) * [math]::Sin($lam), [math]::Cos($lam))
    $dec = [math]::Asin([math]::Sin($eps) * [math]::Sin($lam))
    $ha = (280.46061837 + 360.98564736629 * $n + $Longitude) * $rad - $ra
    $lat = $Latitude * $rad
    return [math]::Asin([math]::Sin($lat) * [math]::Sin($dec) + [math]::Cos($lat) * [math]::Cos($dec) * [math]::Cos($ha)) / $rad
}

# Darkest class first: the lowest sky quality (mag/arcsec^2) that still counts as that class. From the
# table in Wikipedia's "Bortle scale". Below the last one: 8, which stands for 8 or 9.
$BortleSteps = @(@(21.76, 1), @(21.6, 2), @(21.3, 3), @(20.8, 4), @(20.3, 4.5), @(19.25, 5), @(18.5, 6), @(18.0, 7))
$DarkestDaylight = 16.0   # brighter than this is twilight, daylight or a lamp; the only check until the GPS has a position

function Get-Bortle {
    # Sky quality -> Bortle class, or $null if it isn't night. Position $null = not known.
    param([double]$SkyQuality, $Latitude, $Longitude, [double]$UnixTime)
    if ($SkyQuality -lt $DarkestDaylight) { return $null }
    if ($null -ne $Latitude -and $null -ne $Longitude -and (Get-SunAltitude $Latitude $Longitude $UnixTime) -gt -18) { return $null }
    foreach ($s in $BortleSteps) { if ($SkyQuality -ge $s[0]) { return [double]$s[1] } }
    return 8.0
}

# ---------------------------------------------------------------- what the two devices serve

# ASCOM Observing Conditions properties -> reading. Units are the sensor's (metric), as ASCOM wants.
$OcSensors = [ordered]@{
    'CloudCover'     = @{ Key = 'CloudIndex'; Desc = 'Uranus cloud index (%), from the infrared sky temperature' }
    'DewPoint'       = @{ Key = 'DewPoint'; Desc = 'Uranus dew point (deg C)' }
    'Humidity'       = @{ Key = 'Humidity'; Desc = 'Uranus relative humidity (%)' }
    'Pressure'       = @{ Key = 'StationPressure'; Desc = 'Uranus barometer, pressure at the site (hPa), not sea level' }
    'SkyBrightness'  = @{ Key = 'Lux'; Desc = 'Uranus sky-quality sensor, sky brightness (lux)' }
    'SkyQuality'     = @{ Key = 'SkyQuality'; Desc = 'Uranus sky-quality sensor (mag/arcsec^2)' }
    'SkyTemperature' = @{ Key = 'SkyTemperature'; Desc = 'Uranus infrared sky temperature (deg C)' }
    'Temperature'    = @{ Key = 'Temperature'; Desc = 'Uranus ambient temperature (deg C)' }
}
$OcNotImplemented = @('RainRate', 'StarFWHM', 'WindDirection', 'WindGust', 'WindSpeed')

function New-Gauge {
    # Gauges start at $NoValue, so "no value" is inside their range, as ASCOM asks.
    param([string]$Name, [string]$Key, [double]$Max, [double]$Step, [string]$Desc, [double]$Min = $NoValue)
    return [pscustomobject]@{ Name = $Name; Key = $Key; Min = $Min; Max = $Max; Step = $Step; Desc = $Desc }
}
$BaseGauges = @(
    (New-Gauge 'Sensor answering (1 yes, 0 no)' 'DriverAnswering' 1 1 'Whether the Uranus is answering now. The other gauges read -9999 when they have no current value' 0)
    (New-Gauge 'Seconds since last answer' 'DriverAnswerAge' 4294967295 1 'Seconds since the Uranus last answered')
    (New-Gauge 'Air temperature (deg C)' 'Temperature' 200 0.01 'Same reading as on the Weather tab')
    (New-Gauge 'Dew point (deg C)' 'DewPoint' 200 0.01 'Same reading as on the Weather tab')
    (New-Gauge 'Sky temperature (deg C)' 'SkyTemperature' 200 0.01 'Infrared sky temperature, same reading as on the Weather tab')
    (New-Gauge 'Pressure at the site (hPa)' 'StationPressure' 2000 0.01 'Same reading as on the Weather tab; not sea level')
    (New-Gauge 'Sea-level pressure (hPa)' 'SeaLevelPressure' 2000 0.01 'Relative (sea-level) pressure. The sensor needs a GPS position for it (its altitude); no value until then')
    (New-Gauge 'Altitude (m)' 'Altitude' 10000 0.01 'GPS altitude with a GPS position; without one, only an estimate from the pressure that moves with the weather')
    (New-Gauge 'IR sensor temperature (deg C)' 'IrSensorTemperature' 150 0.01 'Temperature of the infrared sensor itself')
    (New-Gauge 'Ambient minus sky (deg C)' 'TempDifference' 200 0.01 'Temperature difference behind the cloud index, as corrected by the sensor: not simply temperature minus sky temperature')
    (New-Gauge 'IR emissivity' 'Emissivity' 1 0.01 'Infrared emissivity setting (1.00 = sky)')
    (New-Gauge 'Sky quality (mag/arcsec2)' 'SkyQuality' 100 0.01 'Same reading as on the Weather tab; higher = darker')
    (New-Gauge 'Bortle (estimate, sky right now)' 'Bortle' 9 0.5 'Worked out from the sky quality: 1 = darkest, 8 = 8 or 9. Moonlight and clouds change it. No value in daylight or twilight (twilight is known only once the GPS has a position)')
    (New-Gauge 'Naked-eye limit NELM (mag)' 'Nelm' 50 0.01 'Naked-eye limiting magnitude from the last sky-quality measurement')
    (New-Gauge 'Sky raw full spectrum' 'RawFull' 4294967295 1 'Raw full-spectrum count of the last sky-quality measurement')
    (New-Gauge 'Sky raw visual' 'RawVisual' 4294967295 1 'Raw visual count of the last sky-quality measurement')
    (New-Gauge 'Sky raw infrared' 'RawInfrared' 4294967295 1 'Raw infrared count of the last sky-quality measurement')
    (New-Gauge 'GPS fix (0 none, 3 = 3D)' 'GpsFix' 3 1 'GPS fix status')
    (New-Gauge 'GPS satellites' 'Satellites' 99 1 'Satellites in the fix (4 or more for a 3D fix)')
    (New-Gauge 'GPS latitude (deg)' 'Latitude' 90 0.00001 'Latitude from the GPS; no value until it has a position')
    (New-Gauge 'GPS longitude (deg)' 'Longitude' 180 0.00001 'Longitude from the GPS; no value until it has a position')
    (New-Gauge 'GPS time (Unix seconds)' 'GpsTime' 4294967295 1 'GPS time as Unix time (seconds since 1970 UTC); no value until the GPS has set it')
    (New-Gauge 'GPS time zone offset (h)' 'GpsTimezone' 24 1 'Time zone offset the sensor uses, daylight saving included')
    (New-Gauge 'GPS field 7' 'GpsField7' 100000 0.01 'Pegasus''s command document says speed (km/h), but firmware 1.5 sends one field more than it lists, so fields 7 to 9 are not certain')
    (New-Gauge 'GPS field 8' 'GpsField8' 1000000000 0.00001 'Not in Pegasus''s command document (it lists 8 GPS fields, ending with bearing; firmware 1.5 sends 9)')
    (New-Gauge 'GPS field 9' 'GpsField9' 1000000000 0.00001 'Not in Pegasus''s command document (it lists 8 GPS fields, ending with bearing; firmware 1.5 sends 9)')
    (New-Gauge 'Moon phase' 'MoonPhase' 1000 0.01 'Moon phase as the sensor reports it; no value until the GPS has set its clock')
    (New-Gauge 'Moon waxing (1) or waning (2)' 'MoonType' 2 1 '1 = waxing, 2 = waning; no value until the GPS has set the clock')
    (New-Gauge 'Moon visible (%)' 'MoonVisibility' 100 0.01 'Moon visibility percentage; no value until the GPS has set the clock')
    (New-Gauge 'Moon field 4' 'MoonField4' 1000000000 0.00001 'Not in Pegasus''s command document (it lists 3 moon fields; firmware 1.5 sends 5)')
    (New-Gauge 'Moon field 5' 'MoonField5' 1000000000 0.00001 'Not in Pegasus''s command document (it lists 3 moon fields; firmware 1.5 sends 5)')
    (New-Gauge 'Astronomical sunrise (min after midnight)' 'Sunrise' 100000 0.01 'Astronomical sunrise, local time, minutes after midnight; no value until the GPS has a position')
    (New-Gauge 'Astronomical sunset (min after midnight)' 'Sunset' 100000 0.01 'Astronomical sunset, local time, minutes after midnight; no value until the GPS has a position')
    (New-Gauge 'Moon phase (sun report)' 'AsMoonPhase' 1000 0.01 'Moon phase from the sunrise/sunset report; no value until the GPS has set the clock')
    (New-Gauge 'Supply voltage (V)' 'Voltage' 30 0.01 'Battery voltage, or USB voltage on USB power')
    (New-Gauge 'Firmware version' 'Firmware' 1000 0.01 'Sensor firmware version')
    (New-Gauge 'Memory records used' 'MemoryRecords' 4294967295 1 'Readings stored in the sensor''s memory banks')
    (New-Gauge 'Memory last record' 'MemoryLastRecord' 4294967295 1 'Number of the last stored record since first use')
    (New-Gauge 'Setting: display units (0 metric, 1 imperial)' 'SetUnits' 1 1 'Sensor display only; the driver always gets metric')
    (New-Gauge 'Setting: NMEA on RJ12 (0 off, 1 on)' 'SetNmeaRj12' 1 1 'GPS NMEA output on the RJ12 socket')
    (New-Gauge 'Setting: display on while polled (0 off, 1 on)' 'SetOledWhilePolled' 1 1 'Keep the display on while a program reads the sensor')
    (New-Gauge 'Setting: NMEA on USB (0 off, 1 on)' 'SetNmeaUsb' 1 1 'GPS NMEA output on USB (stops normal replies while on)')
    (New-Gauge 'Setting: sleep after (min)' 'SetSleepMinutes' 1440 1 'Sleep time on battery; ignored on USB power')
    (New-Gauge 'Setting: sky-quality offset (mag)' 'SetSqmOffset' 10000 0.01 'Sky-quality calibration offset')
    (New-Gauge 'Setting: time zone offset (h)' 'SetTimezone' 24 1 'Configured UTC offset, daylight saving included')
    (New-Gauge 'Setting: clear-sky difference (deg C)' 'SetCloudClearLimit' 1000 0.01 'The ambient minus sky difference at which the sensor calls the sky clear')
    (New-Gauge 'Setting: temperature offset (deg C)' 'SetTemperatureOffset' 10000 0.01 'Temperature sensor offset')
    (New-Gauge 'Setting: humidity offset (%)' 'SetHumidityOffset' 1000000 0.01 'Humidity sensor offset')
)

# Imperial units: what kind of number a gauge holds decides how it is converted.
$GaugeKinds = @{
    'Temperature' = 'temperature'; 'DewPoint' = 'temperature'; 'SkyTemperature' = 'temperature'; 'IrSensorTemperature' = 'temperature'
    'TempDifference' = 'difference'; 'SetCloudClearLimit' = 'difference'; 'SetTemperatureOffset' = 'difference'
    'StationPressure' = 'pressure'; 'SeaLevelPressure' = 'pressure'; 'Altitude' = 'length'
}
function ConvertTo-GaugeUnit {
    param([string]$Key, [double]$Value, [string]$To = $script:GaugeUnits)
    if ($To -ne 'Imperial') { return $Value }
    switch ($GaugeKinds[$Key]) {
        'temperature' { return [math]::Round($Value * 1.8 + 32, 2) }
        'difference' { return [math]::Round($Value * 1.8, 2) }
        'pressure' { return [math]::Round($Value / 33.8638866667, 2) }
        'length' { return [math]::Round($Value / 0.3048, 2) }
    }
    return $Value
}
function Get-GaugeList {
    # The gauges with names and ranges in these units.
    param([string]$For)
    foreach ($g in $BaseGauges) {
        $c = $g.PSObject.Copy()
        if ($For -eq 'Imperial' -and $GaugeKinds.ContainsKey($g.Key)) {
            $c.Name = $g.Name.Replace('(deg C)', '(deg F)').Replace('(hPa)', '(inHg)').Replace('(m)', '(ft)')
            $c.Max = [math]::Ceiling((ConvertTo-GaugeUnit $g.Key $g.Max $For))
        }
        $c
    }
}
$GaugeUnits = 'Metric'
$Gauges = @(Get-GaugeList $GaugeUnits)

# ---------------------------------------------------------------- settings (pure functions)

# Settings of the driver itself, kept in <InstanceName>.settings.json next to the script. Up to version
# 1.4 SaveReadings was CsvLog, saved as off with every other change: that old name is left unread, so
# the charts get their readings after an update too.
$SettingRanges = @{ 'PollSeconds' = @(1, 3600); 'SkyQualityMinutes' = @(0, 1440); 'CloudAverageMinutes' = @(0, 120) }
$SettingNames = @('Units', 'PollSeconds', 'SkyQualityMinutes', 'CloudAverageMinutes', 'SaveReadings', 'ComPort', 'GaugeUnits')
function ConvertTo-Setting {
    # -> the value in its proper type, or $null if it isn't valid for this setting
    param([string]$Name, $Value)
    if ($Name -in 'Units', 'GaugeUnits') {
        if ("$Value" -ieq 'Metric') { return 'Metric' }
        if ("$Value" -ieq 'Imperial') { return 'Imperial' }
        return $null
    }
    if ($Name -eq 'SaveReadings') { if ($Value -is [bool]) { return $Value } return $null }
    if ($Name -eq 'ComPort') { if ("$Value" -match '^$|^COM\d{1,3}$') { return "$Value".ToUpperInvariant() } return $null }
    $n = 0
    if (-not $SettingRanges.ContainsKey($Name) -or -not [int]::TryParse("$Value".Trim(), [System.Globalization.NumberStyles]::Integer, $Inv, [ref]$n)) { return $null }
    if ($n -lt $SettingRanges[$Name][0] -or $n -gt $SettingRanges[$Name][1]) { return $null }
    return $n
}

# Settings kept in the sensor. It takes whole numbers: Scale of them make one degree, % or magnitude.
$SensorSettings = [ordered]@{
    'clear' = @{ Command = 'C7'; Key = 'SetCloudClearLimit'; Scale = 1; Min = 5; Max = 60; Label = 'Clear-sky level' }
    'temp'  = @{ Command = 'CA'; Key = 'SetTemperatureOffset'; Scale = 100; Min = -10; Max = 10; Label = 'Temperature correction' }
    'hum'   = @{ Command = 'CB'; Key = 'SetHumidityOffset'; Scale = 1; Min = -50; Max = 50; Label = 'Humidity correction' }
    'sky'   = @{ Command = 'C4'; Key = 'SetSqmOffset'; Scale = 100; Min = -9.99; Max = 9.99; Label = 'Sky-quality correction' }
}
function ConvertTo-SensorNumber {
    # What the user typed, in the units shown on the page -> the sensor's whole number; $null = not a number
    param([string]$Id, [string]$Text, [string]$Shown)
    $def = $SensorSettings[$Id]
    $d = 0.0
    if (-not [double]::TryParse($Text.Trim(), ([System.Globalization.NumberStyles]'AllowLeadingSign, AllowDecimalPoint'), $Inv, [ref]$d) -or [double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $null }
    if ($Shown -eq 'Imperial' -and $GaugeKinds[$def.Key] -eq 'difference') { $d = $d / 1.8 }
    if ([math]::Abs($d) -gt 100000) { $d = 100000 * [math]::Sign($d) }
    return [int][math]::Round($d * $def.Scale, [System.MidpointRounding]::AwayFromZero)
}
function ConvertFrom-SensorNumber {
    # The sensor's whole number -> the text shown on the page
    param([string]$Id, [int]$Number, [string]$Shown)
    $def = $SensorSettings[$Id]
    return (ConvertTo-GaugeUnit $def.Key ($Number / $def.Scale) $Shown).ToString('0.##', $Inv)
}
function Get-ClearSkyNumber {
    # The clear-sky level that makes the sky as it is now read as clear, or $null if it can't be clear.
    # The sensor's cloud index is 0 % once the difference reaches the level and goes in steps of 5 %, so
    # stay a little under it: otherwise a clear sky would flicker between 0 and 5 %.
    param([double]$Difference)
    if ($Difference -lt 10) { return $null }
    return [int][math]::Min([math]::Floor($Difference - 1), $SensorSettings['clear'].Max)
}

function Test-PortTaken {
    # Does a program listen on this port already? Also one that listens on all addresses, which
    # Windows would let this driver bind next to.
    param($EndPoints, [int]$PortNumber)
    foreach ($e in $EndPoints) {
        if ($e.Port -eq $PortNumber -and $e.Address.ToString() -in '127.0.0.1', '0.0.0.0', '::') { return $true }
    }
    return $false
}

# ---------------------------------------------------------------- if dot-sourced (tests), stop here
if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------- logging

$Here = $PSScriptRoot
$Self = $PSCommandPath
$ShortcutName = 'Uranus Alpaca driver.lnk'
$PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:LogFile = $LogPath
if (-not $script:LogFile) { $script:LogFile = Join-Path $Here 'UranusAlpaca.log' }

function Write-Log {
    param([string]$Message)
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $Inv) + '  ' + $Message
    try { Write-Host $line } catch { }   # fails when the hidden console is gone
    # Someone may have the log open: try again, then write this line to the TEMP folder instead.
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) 'UranusAlpaca.log'
    foreach ($file in $script:LogFile, $script:LogFile, $script:LogFile, $temp) {
        try {
            if ((Test-Path -LiteralPath $file) -and ((Get-Item -LiteralPath $file -ErrorAction Stop).Length -gt 200KB)) {
                $keep = Get-Content -LiteralPath $file -Tail 500 -ErrorAction Stop
                Set-Content -LiteralPath $file -Value $keep -Encoding UTF8 -ErrorAction Stop
            }
            Add-Content -LiteralPath $file -Value $line -Encoding UTF8 -ErrorAction Stop
            return
        }
        catch { Start-Sleep -Milliseconds 100 }
    }
}

# ---------------------------------------------------------------- settings files

$SettingsFile = Join-Path $Here ($InstanceName + '.settings.json')
$OriginalFile = Join-Path $Here ($InstanceName + '.sensor-original.json')
$CsvFolder = Join-Path $Here 'UranusReadings'

function Read-JsonFile {
    # -> @{ State = 'none', 'ok', 'bad' (not JSON) or 'locked'; Values = hashtable }
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ State = 'none'; Values = @{} } }
    $text = $null
    foreach ($i in 1..5) {
        try { $text = [System.IO.File]::ReadAllText($Path); break } catch { Start-Sleep -Milliseconds 100 }
    }
    if ($null -eq $text) { return @{ State = 'locked'; Values = @{} } }
    try { $o = ConvertFrom-Json -InputObject $text -ErrorAction Stop } catch { $o = $null }
    if ($o -isnot [System.Management.Automation.PSCustomObject]) { return @{ State = 'bad'; Values = @{} } }
    $h = @{}
    foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
    return @{ State = 'ok'; Values = $h }
}

function Write-JsonFile {
    # Written beside the file and then swapped in, so a crash or power cut never leaves half a file. Throws.
    param([string]$Path, $Values)
    $new = $Path + '.new'
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Values -Depth 4))
    $fs = [System.IO.File]::Create($new)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }   # really on the disk
    if (Test-Path -LiteralPath $Path) { [System.IO.File]::Replace($new, $Path, [NullString]::Value) }
    else { [System.IO.File]::Move($new, $Path) }
}

function Save-Setting {
    # Throws if they can't be saved.
    param([hashtable]$Values)
    if ($script:SettingsLocked) { throw ('Another program has {0} open. Close it and try again.' -f $SettingsFile) }
    Write-JsonFile $SettingsFile $Values
}

function Get-SavedSettings {
    # The saved settings on top of the defaults. Anything unusable is left at its default and logged.
    param([hashtable]$Defaults)
    $s = $Defaults.Clone()
    $f = Read-JsonFile $SettingsFile
    $script:SettingsLocked = $f.State -eq 'locked'   # then nothing may be saved over it
    if ($f.State -eq 'bad') {
        try { Move-Item -LiteralPath $SettingsFile -Destination ($SettingsFile + '.bad') -Force -ErrorAction Stop } catch { }
        Write-Log ('The settings file could not be understood. Using the defaults; the old file is kept as {0}.bad.' -f (Split-Path -Leaf $SettingsFile))
    }
    elseif ($f.State -eq 'locked') { Write-Log 'The settings file could not be opened. Using the defaults until it can be.' }
    foreach ($n in $SettingNames) {
        if (-not $f.Values.ContainsKey($n)) { continue }
        $v = ConvertTo-Setting $n $f.Values[$n]
        if ($null -eq $v) { Write-Log ('Saved setting {0} = "{1}" is not valid. Using {2}.' -f $n, $f.Values[$n], $s[$n]) }
        else { $s[$n] = $v }
    }
    if (-not $f.Values.ContainsKey('GaugeUnits')) { $s['GaugeUnits'] = $s['Units'] }
    return $s
}

$DefaultSettings = @{
    Units = (ConvertTo-Setting 'Units' $Units); PollSeconds = $PollSeconds; SkyQualityMinutes = $SkyQualityMinutes
    CloudAverageMinutes = 0; SaveReadings = $true; ComPort = $ComPort.ToUpperInvariant(); GaugeUnits = (ConvertTo-Setting 'Units' $Units)
}

# ---------------------------------------------------------------- install / uninstall / stop

$OptionNames = @('Port', 'ComPort', 'PollSeconds', 'SkyQualityMinutes', 'StaleSeconds', 'Units', 'GpsPort')
$OptionArgs = ''
$ShortcutArgs = ''      # -Install keeps these in the shortcut and the others in the settings file
$ChosenSettings = @{}
$script:Given = @($PSBoundParameters.Keys)
foreach ($name in $OptionNames) {
    if (-not $PSBoundParameters.ContainsKey($name)) { continue }
    $isSetting = $name -in $SettingNames
    if ($isSetting) { $ChosenSettings[$name] = ConvertTo-Setting $name $PSBoundParameters[$name] }
    if ("$($PSBoundParameters[$name])" -eq '') { continue }
    $OptionArgs += ' -{0} {1}' -f $name, $PSBoundParameters[$name]
    if (-not $isSetting) { $ShortcutArgs += ' -{0} {1}' -f $name, $PSBoundParameters[$name] }
}
# What the watcher passes on to the driver it starts: the same options, plus the tests' own.
$ChildArgs = $OptionArgs + ' -InstanceName ' + $InstanceName
if ($DeviceTcp) { $ChildArgs += ' -DeviceTcp ' + $DeviceTcp }
if ($LogPath) { $ChildArgs += ' -LogPath "' + $LogPath + '"' }
$MutexName = 'Local\' + $InstanceName + 'Driver'
$WatchMutexName = 'Local\' + $InstanceName + 'Watch'
$AliveEventName = 'Local\' + $InstanceName + 'Alive'   # the driver sets it on every pass of its main loop
$StopEventName = 'Local\' + $InstanceName + 'Stop'

function Get-ShortcutPath {
    $folder = $StartupFolder
    if (-not $folder) { $folder = [Environment]::GetFolderPath('Startup') }
    if (-not $folder) { throw "Windows didn't report a Startup folder for this user." }
    return Join-Path $folder $ShortcutName
}

function Get-MenuShortcutPath {
    # "Uranus settings" in the Start menu opens the settings page.
    $folder = $StartupFolder
    if (-not $folder) { $folder = [Environment]::GetFolderPath('Programs') }
    if (-not $folder) { return $null }
    return Join-Path $folder 'Uranus settings.url'
}

function Test-DriverRunning {
    # The driver itself, or the watcher that would start it again.
    foreach ($name in $MutexName, $WatchMutexName) {
        $m = $null
        if ([System.Threading.Mutex]::TryOpenExisting($name, [ref]$m)) { $m.Dispose(); return $true }
    }
    return $false
}

function Stop-Driver {
    # Asks the running driver to stop and waits up to 15 s. Returns $true if none is left running.
    $ev = $null
    if (-not [System.Threading.EventWaitHandle]::TryOpenExisting($StopEventName, [ref]$ev)) {
        return -not (Test-DriverRunning)
    }
    [void]$ev.Set()
    $ev.Dispose()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 15) {
        if (-not (Test-DriverRunning)) { return $true }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Save-ChosenSetting {
    # The options given with -Install that belong in the settings file
    if (-not $ChosenSettings.Count) { return }
    try {
        $s = Get-SavedSettings $DefaultSettings
        foreach ($k in $ChosenSettings.Keys) { $s[$k] = $ChosenSettings[$k] }
        $s['GaugeUnits'] = $s['Units']
        Save-Setting $s
    }
    catch { Write-Host ('The settings could not be saved ({0}). Set them on the settings page instead.' -f $_.Exception.Message) -ForegroundColor Red }
}

function Install-Driver {
    $lnkPath = Get-ShortcutPath
    $folder = Split-Path -Parent $lnkPath
    if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Force -Path $folder | Out-Null }

    $shell = New-Object -ComObject WScript.Shell
    # Options of an earlier installation that weren't given now are kept. Version 1.2 had all of them in
    # the shortcut; the settings file, once there, has the last word on the ones it holds.
    if (Test-Path -LiteralPath $lnkPath) {
        $old = $shell.CreateShortcut($lnkPath).Arguments
        foreach ($name in $OptionNames) {
            if ($script:Given -contains $name -or $old -notmatch (' -{0} (\S+)' -f $name)) { continue }
            $value = $Matches[1]
            if ($name -in $SettingNames) {
                $v = ConvertTo-Setting $name $value
                if ($null -ne $v -and -not (Test-Path -LiteralPath $SettingsFile)) { $ChosenSettings[$name] = $v }
            }
            elseif ($value -match '^\d{1,5}$') {
                $script:ShortcutArgs += ' -{0} {1}' -f $name, $value
                if ($name -eq 'Port') { $script:Port = [int]$value }
            }
        }
    }
    $psArguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $Self + '" -Watch' + $script:ShortcutArgs
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $build = 0
    try { $build = [int](Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber).CurrentBuildNumber }
    catch { }
    if ($build -ge 17763 -and (Test-Path -LiteralPath $conhost)) {
        # Windows 10 1809 and later: no console window at all (Windows 11 would otherwise hand the
        # console to Windows Terminal, which flashes its window).
        $target = $conhost
        $arguments = '--headless "' + $PsExe + '" ' + $psArguments
    }
    else {
        $target = $PsExe
        $arguments = $psArguments
    }
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath = $target
    $lnk.Arguments = $arguments
    $lnk.WorkingDirectory = $Here
    $lnk.WindowStyle = 7
    $lnk.Description = 'ASCOM Alpaca driver for the Pegasus Uranus Meteo Sensor'
    $lnk.Save()

    $check = $shell.CreateShortcut($lnkPath)
    if (-not (Test-Path -LiteralPath $lnkPath) -or $check.Arguments -cne $arguments) {
        Write-Host "The shortcut couldn't be saved at $lnkPath." -ForegroundColor Red
        return 1
    }
    Write-Host "Installed: $lnkPath"
    if (Test-DriverRunning) {
        Write-Host 'Stopping the driver that is already running, so the new settings take effect.'
        if (-not (Stop-Driver)) {
            Write-Host 'The running driver did not stop within 15 s. Sign out and in again to restart it.' -ForegroundColor Red
            Save-ChosenSetting
            return 1
        }
    }
    Save-ChosenSetting
    $menu = Get-MenuShortcutPath
    try { [System.IO.File]::WriteAllText($menu, "[InternetShortcut]`r`nURL=http://127.0.0.1:$Port/setup`r`n") }
    catch { Write-Host ('The Start menu shortcut could not be made ({0}). Open http://127.0.0.1:{1}/setup instead.' -f $_.Exception.Message, $Port) }
    Write-Host 'It starts each time you sign in to Windows. Starting it now.'
    Start-Process -FilePath $lnkPath
    Write-Host ('NINA: Equipment > Weather and Equipment > Switch, pick "Uranus Meteo" and "Uranus Meteo gauges" (Alpaca, port {0}).' -f $Port)
    Write-Host ('Settings: "Uranus settings" in the Start menu, or http://127.0.0.1:{0}/setup in a browser.' -f $Port)
    Write-Host ('Status is written to ' + $script:LogFile)
    return 0
}

function Uninstall-Driver {
    $lnkPath = Get-ShortcutPath
    $rc = 0
    if (Test-Path -LiteralPath $lnkPath) {
        Remove-Item -LiteralPath $lnkPath -Force
        if (Test-Path -LiteralPath $lnkPath) { Write-Host "Couldn't remove $lnkPath." -ForegroundColor Red; $rc = 1 }
        else { Write-Host "Removed: $lnkPath" }
    }
    else { Write-Host "Nothing to remove: $lnkPath doesn't exist." }
    $menu = Get-MenuShortcutPath
    if ($menu -and (Test-Path -LiteralPath $menu)) { Remove-Item -LiteralPath $menu -Force; Write-Host "Removed: $menu" }
    if (Test-DriverRunning) {
        if (Stop-Driver) { Write-Host 'Stopped the running driver.' }
        else { Write-Host 'The running driver did not stop within 15 s.' -ForegroundColor Red; $rc = 1 }
    }
    return $rc
}

if ($Install -and ($Uninstall -or $Stop)) { Write-Host 'Use -Install, -Uninstall or -Stop, not two at once.' -ForegroundColor Red; exit 1 }
if ($Uninstall -and $Stop) { Write-Host 'Use -Uninstall or -Stop, not both.' -ForegroundColor Red; exit 1 }
if ($Install) { exit (Install-Driver) }
if ($Uninstall) { exit (Uninstall-Driver) }
if ($Stop) {
    if (-not (Test-DriverRunning)) { Write-Host 'The driver is not running.'; exit 0 }
    if (Stop-Driver) { Write-Host 'Stopped the driver.'; exit 0 }
    Write-Host 'The driver did not stop within 15 s.' -ForegroundColor Red; exit 1
}

function Start-Watch {
    # Runs the driver as a second process and starts it again if it ends by itself or hangs. A driver that
    # was told to stop (or found another one running) ends with exit code 0.
    $first = $false
    $watchMutex = New-Object System.Threading.Mutex($true, $WatchMutexName, [ref]$first)
    if (-not $first) { Write-Log 'The Uranus Alpaca driver is already running. Nothing to do.'; return }
    $ev = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, $StopEventName)
    $alive = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, $AliveEventName)
    $pause = 10
    $again = ''
    try {
        while (-not $ev.WaitOne(0)) {
            $since = Get-Now
            $why = ''
            try {
                $child = Start-Process -FilePath $PsExe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $Self + '"' + $ChildArgs + $again) -NoNewWindow -PassThru -ErrorAction Stop
                [void]$child.Handle   # keeps the exit code readable after it ends
                $quiet = 0   # half-second rounds without a sign of life (not clock time: the PC may sleep)
                while (-not $child.WaitForExit(500)) {
                    if ($alive.WaitOne(0)) { $quiet = 0 } else { $quiet++ }
                    if ($quiet -ge 2 * $HangSeconds) {
                        Write-Log ('The driver has not responded for {0} s. Ending it.' -f $HangSeconds)
                        $child.Kill()
                        [void]$child.WaitForExit(10000)
                        break
                    }
                    if ($ev.WaitOne(0)) {
                        if (-not $child.WaitForExit(10000)) { $child.Kill(); Write-Log 'The driver did not stop by itself within 10 s, so it was ended.' }
                        break
                    }
                }
                if ($ev.WaitOne(0)) { return }
                if ($child.ExitCode -eq 0) { return }
                $why = 'The driver stopped by itself (exit code {0}).' -f $child.ExitCode
            }
            catch { $why = 'The driver could not be started ({0}).' -f $_.Exception.Message }
            $again = ' -Restarted'
            if ((Get-Now) - $since -gt 300) { $pause = 10 }
            Write-Log ('{0} Starting it again in {1} s.' -f $why, $pause)
            if ($ev.WaitOne($pause * 1000)) { return }
            $pause = [math]::Min($pause * 2, 300)
        }
    }
    finally {
        $ev.Dispose()
        $alive.Dispose()
        $watchMutex.ReleaseMutex()
        $watchMutex.Dispose()
    }
}
if ($Watch) { Start-Watch; exit 0 }

# ---------------------------------------------------------------- the sensor connection

$script:Sensor = $null          # @{ Kind; Port; Tcp; Stream; Name; Buffer }
$script:Readings = @{}          # key -> @{ V = double; T = seconds on Get-Now's clock }
$script:SensorSerial = ''
$script:SensorStatus = 'Starting'
$script:LastAnswer = $null       # when the sensor last answered a reading command; $null = never
$script:OpenedAt = 0.0
$script:NextPoll = 0.0
$script:NextSkyQuality = 0.0
$script:SkyOnce = $false       # measure once although the interval is 0
$script:SkyStarted = $null       # when the driver started a measurement whose result isn't in yet
$script:LastSkyLine = ''         # the sensor's last sky-quality reply since it was connected ('' = none yet)
$SkyRepeatSeconds = 30           # an unchanged reply this long after the start is a new, equal measurement
$script:GpsHasFix = $false
$script:GpsPosition = $null    # see Confirm-GpsPosition
$script:GpsClockSet = $false     # the GPS has set the sensor's clock (moon values need it)
$script:SilentPort = ''        # the port that was tried last and didn't answer like a Uranus
$script:SawNmea = $false
$script:LastNotes = @()          # the last two status lines in the log, newest first
$script:CloudHistory = New-Object System.Collections.Queue   # @(time, cloud index), 2 hours at most
$script:CsvRows = New-Object System.Collections.Generic.List[object]   # rows not written yet
$script:NextCsv = 0.0
$script:CsvNoted = $false
$script:Settings = Get-SavedSettings $DefaultSettings

function Set-DriverOption {
    # Puts the settings to work: the rest of the script reads these variables.
    $script:PollSeconds = $script:Settings.PollSeconds
    $script:SkyQualityMinutes = $script:Settings.SkyQualityMinutes
    $script:ComPort = $script:Settings.ComPort
    $script:FreshLimit = 2 * $script:PollSeconds + 5
    $script:StaleLimit = [math]::Max($StaleSeconds, $script:FreshLimit)
}
Set-DriverOption

function Set-GaugeUnit {
    # The units the Switch serves. A program reads the gauge names, units included, only when it connects,
    # so they change only then: it must never show deg F values under a deg C name. They are saved for a
    # driver that is restarted while a program stays connected.
    param([string]$To)
    $script:GaugeUnits = $To
    $script:Gauges = @(Get-GaugeList $To)
    if ($script:Settings.GaugeUnits -ne $To) {
        $script:Settings.GaugeUnits = $To
        try { Save-Setting $script:Settings } catch { Write-Log ('The settings could not be saved ({0}).' -f $_.Exception.Message) }
    }
}
if ($Restarted) { Set-GaugeUnit $script:Settings.GaugeUnits } else { Set-GaugeUnit $script:Settings.Units }

function Update-LockedSetting {
    # The settings file was in use by another program at the start: use it as soon as it can be read.
    if (-not $script:SettingsLocked) { return }
    try { [System.IO.File]::OpenRead($SettingsFile).Close() } catch [System.IO.FileNotFoundException] { } catch { return }
    $script:Settings = Get-SavedSettings $DefaultSettings
    if ($script:SettingsLocked) { return }
    Set-DriverOption
    if ($script:Settings.ComPort) { Close-Sensor }
    $script:NextSkyQuality = [math]::Min($script:NextSkyQuality, (Get-Now) + 60 * $script:Settings.SkyQualityMinutes)
    # A driver started again after a crash goes on with the units the connected program knows.
    if ($Restarted) { Set-GaugeUnit $script:Settings.GaugeUnits } elseif (-not $script:SwConnected) { Set-GaugeUnit $script:Settings.Units }
    Write-Log 'The settings file could be read now. Using the saved settings.'
}

function Set-Status {
    param([string]$Note)
    $script:SensorStatus = $Note
    # Two ports that take turns without an answer would otherwise fill the log with the same two lines.
    if ($Note -like 'Reading the Uranus on *') {
        if ($script:LastNotes[0] -ne $Note) { Write-Log $Note }
        $script:LastNotes = @($Note)
    }
    elseif ($Note -notin $script:LastNotes) { Write-Log $Note; $script:LastNotes = @($Note) + @($script:LastNotes | Select-Object -First 1) }
}

function Get-UranusComPort {
    # The COM ports of every Uranus that is plugged in.
    $found = @(Get-CimInstance -ClassName Win32_PnPEntity -Filter "Name LIKE '%(COM%'" -OperationTimeoutSec 10 -ErrorAction SilentlyContinue |
            Where-Object { $_.PNPDeviceID -like ('USB\' + $UsbId + '*') })
    foreach ($dev in $found) {
        if ($dev.Name -match '\((COM\d+)\)') { $Matches[1] }
    }
}

function Find-SensorComPort {
    # Only a port that has the Uranus's USB ID right now: Windows can give a number picked earlier to
    # another device, such as the mount. The ID isn't the Uranus's alone (boards with the LUFA USB
    # library's bootloader have it too), so after one that didn't answer the next one gets its turn.
    $have = @(Get-UranusComPort)
    if ($ComPort) { if ($have -contains $ComPort) { return $ComPort } return $null }
    if (-not $have.Count) { return $null }
    return $have[([array]::IndexOf($have, $script:SilentPort) + 1) % $have.Count]
}

function Close-Sensor {
    if ($script:Sensor) {
        try { if ($script:Sensor.Port) { $script:Sensor.Port.Close() } } catch { }
        try { if ($script:Sensor.Tcp) { $script:Sensor.Tcp.Close() } } catch { }
    }
    $script:Sensor = $null
    $script:GpsPosition = $null
}

function Read-SensorSerial {
    $sr = Invoke-SensorCommand 'SR'
    if ($sr -and $sr.StartsWith('SR:')) { $script:SensorSerial = $sr.Substring(3).Trim() }
}

function Open-Sensor {
    Close-Sensor
    if ($DeviceTcp) {
        $hostPart, $portPart = $DeviceTcp.Split(':')
        $tcp = New-Object System.Net.Sockets.TcpClient
        try { $tcp.Connect($hostPart, [int]$portPart) }
        catch { Set-Status ('Stand-in sensor at {0} is not answering.' -f $DeviceTcp); return $false }
        $stream = $tcp.GetStream()
        $script:Sensor = @{ Kind = 'tcp'; Tcp = $tcp; Port = $null; Stream = $stream; Name = $DeviceTcp; Buffer = '' }
    }
    else {
        $name = Find-SensorComPort
        if (-not $name) {
            if ($ComPort) { Set-Status ('No Uranus is on {0}, the COM port picked in the settings. Plug it in there, or set COM port to Automatic.' -f $ComPort) }
            else { Set-Status 'Uranus sensor not found (looking for USB VID 03EB PID 204A). Plug it in.' }
            return $false
        }
        $sp = New-Object System.IO.Ports.SerialPort $name, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
        $sp.DtrEnable = $true
        $sp.WriteTimeout = 1000
        try { $sp.Open() }
        catch {
            $why = $_.Exception.Message
            if ($_.Exception.InnerException) { $why = $_.Exception.InnerException.Message }
            Set-Status ('Uranus found on {0} but the port could not be opened (another program has it?): {1}' -f $name, $why)
            $script:SilentPort = $name
            return $false
        }
        # .NET ends the whole program if it cleans up a serial port whose USB device was unplugged.
        # Close-Sensor closes it, so that cleanup isn't needed.
        [System.GC]::SuppressFinalize($sp.BaseStream)
        Start-Sleep -Milliseconds 300
        $script:Sensor = @{ Kind = 'serial'; Tcp = $null; Port = $sp; Stream = $sp.BaseStream; Name = $name; Buffer = '' }
    }
    # Make sure it is a Uranus that answers.
    $script:SawNmea = $false
    $script:SilentPort = $script:Sensor.Name   # until it has answered, also if the next line throws
    $ok = Invoke-SensorCommand 'M#'
    if ($ok -ne 'MS_OK') {
        if ($script:SawNmea) { Set-Status ('The Uranus on {0} is sending GPS text (NMEA) on USB instead of answering. Turn off its NMEA USB output in Pegasus Unity.' -f $script:Sensor.Name) }
        else { Set-Status ('No answer from the Uranus on {0}.' -f $script:Sensor.Name) }
        Close-Sensor
        return $false
    }
    $script:SilentPort = ''
    $script:SensorSerial = ''   # it may be another sensor now
    Read-SensorSerial
    $script:NextSkyQuality = Get-Now
    $script:SkyStarted = $null
    $script:LastSkyLine = ''    # it may have measured while it was away
    $script:OpenedAt = Get-Now
    return $true
}

function Read-SensorBytes {
    # Whatever the sensor has sent so far ('' if nothing). Throws if the connection is gone.
    $s = $script:Sensor
    if ($s.Kind -eq 'serial') {
        if ($s.Port.BytesToRead -gt 0) { return $s.Port.ReadExisting() }
        return ''
    }
    if ($s.Tcp.Available -gt 0) {
        $b = New-Object byte[] ($s.Tcp.Available)
        $n = $s.Stream.Read($b, 0, $b.Length)
        return [System.Text.Encoding]::ASCII.GetString($b, 0, $n)
    }
    if ($s.Tcp.Client.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $s.Tcp.Available -eq 0) {
        throw (New-Object System.IO.IOException 'The stand-in sensor closed the connection.')
    }
    return ''
}

function Invoke-SensorCommand {
    # Sends one command and returns its reply line (blank and stray lines skipped), or $null after
    # 1.5 s. Throws if the connection itself is gone.
    param([string]$Command, [int]$TimeoutMs = 1500)
    $s = $script:Sensor
    if (-not $s) { return $null }
    [void](Read-SensorBytes)   # drop anything left over from before
    $s.Buffer = ''
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($Command + "`r`n")
    $s.Stream.Write($bytes, 0, $bytes.Length)
    # No Flush: Write already waits until the bytes are out, and a serial port's Flush can wait forever.
    $want = Get-ReplyPrefix $Command
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $got = Read-SensorBytes
        if ($got) { $s.Buffer += $got } else { Start-Sleep -Milliseconds 10 }
        while ($true) {
            $nl = $s.Buffer.IndexOf("`n")
            if ($nl -lt 0) { break }
            $line = $s.Buffer.Substring(0, $nl).Trim()
            $s.Buffer = $s.Buffer.Substring($nl + 1)
            if ($line -eq '') { continue }
            if ($line -eq $want -or $line.StartsWith($want + ':', [System.StringComparison]::Ordinal)) { return $line }
            if ($line -match '^\$G[A-Z]{4},') { $script:SawNmea = $true }
        }
    }
    return $null
}

function Save-Reading {
    param([hashtable]$Values, [double]$When)
    foreach ($k in $Values.Keys) { $script:Readings[$k] = @{ V = $Values[$k]; T = $When } }
}

function Get-SkyQualityTime {
    # When was the measurement in this sky-quality reply made? $null = not a new one. The sensor
    # repeats its last measurement, however old, and also while it is making the next one.
    param([string]$Line)
    $known = $script:LastSkyLine
    $script:LastSkyLine = $Line
    if ($known -eq '') { return $null }   # the first one since connecting may be hours old
    $started = $script:SkyStarted
    if ($Line -cne $known) {
        $script:SkyStarted = $null
        if ($null -ne $started) { return $started }
        return (Get-Now)                  # started with the sensor's own button
    }
    if ($null -ne $started -and (Get-Now) - $started -ge $SkyRepeatSeconds) { $script:SkyStarted = $null; return $started }
    return $null
}

function Get-CurrentBortle {
    param([double]$SkyQuality)
    $lat = $null; $lon = $null
    # The last position known since the start: the Uranus doesn't move much.
    if ($script:Readings.ContainsKey('Latitude') -and $script:Readings.ContainsKey('Longitude')) { $lat = $script:Readings['Latitude'].V; $lon = $script:Readings['Longitude'].V }
    # The PC's clock, not the sensor's: it isn't known if the sensor's time depends on its time zone setting.
    $unix = ([DateTime]::UtcNow - (New-Object DateTime 1970, 1, 1)).TotalSeconds
    return Get-Bortle $SkyQuality $lat $lon $unix
}

function Update-CloudAverage {
    if ($script:Settings.CloudAverageMinutes -le 0) { return }
    $from = (Get-Now) - 60 * $script:Settings.CloudAverageMinutes
    $sum = 0.0; $n = 0; $last = 0.0
    foreach ($e in $script:CloudHistory) { if ($e[0] -ge $from) { $sum += $e[1]; $n++; $last = $e[0] } }
    if ($n) { $script:Readings['CloudAverage'] = @{ V = [math]::Round($sum / $n, 1); T = $last } }
}

function Add-CloudReading {
    param([double]$Value)
    $now = Get-Now
    $script:CloudHistory.Enqueue(@($now, $Value))
    while ($now - $script:CloudHistory.Peek()[0] -gt 7200) { [void]$script:CloudHistory.Dequeue() }
    Update-CloudAverage
}

function Confirm-GpsPosition {
    # The position other programs may use: they overwrite the site's with it, so it is asked for twice, and
    # both replies must agree (a damaged reply can look like another place). The altitude must be from
    # the same round, with a 3D fix before and after it: without one it is only a guess from the pressure.
    # -> @{ T; Mode; Lat; Lon; Alt } with gpsd's modes: 1 = no position, 2 = without altitude, 3 = with
    param($Gps, $Altitude)
    if ($null -eq $Gps) { return $script:GpsPosition }   # one missed reply; it expires by itself
    $none = @{ T = Get-Now; Mode = 1 }
    $is3d = @()
    $spots = @($Gps)
    if ($Gps['GpsFix'] -gt 0) {
        $line = Invoke-SensorCommand 'GP'
        if ($line) { $spots += ConvertFrom-UranusReply 'GP' $line }
    }
    if ($spots.Count -ne 2) { return $none }
    foreach ($s in $spots) {
        if ($null -eq $s -or -not ($s['GpsFix'] -gt 0) -or -not $s.ContainsKey('Latitude') -or -not $s.ContainsKey('Longitude') -or -not $s.ContainsKey('Satellites')) { return $none }
        if ([math]::Abs($s['Latitude']) -gt 90 -or [math]::Abs($s['Longitude']) -gt 360) { return $none }
        # Pegasus's document says 3 = 3D in one place and 1 = GPS altitude in another; 3D takes 4 satellites.
        $is3d += $s['GpsFix'] -ge 3 -or ($s['GpsFix'] -eq 1 -and $s['Satellites'] -ge 4)
    }
    if ([math]::Abs($spots[0]['Latitude'] - $spots[1]['Latitude']) -gt 0.01 -or [math]::Abs($spots[0]['Longitude'] - $spots[1]['Longitude']) -gt 0.01) { return $none }
    $p = @{ T = Get-Now; Mode = 2; Lat = $spots[1]['Latitude']; Lon = $spots[1]['Longitude'] }
    if ($p.Lon -gt 180) { $p.Lon -= 360 }
    if ($is3d[0] -and $is3d[1] -and $null -ne $Altitude) { $p.Mode = 3; $p.Alt = $Altitude }
    return $p
}

function Invoke-Poll {
    # Never throws: a lost connection is noted and tried again at the next poll.
    try {
        if (-not $script:Sensor) {
            if (-not (Open-Sensor)) { return }
            Set-Status ('Reading the Uranus on {0} (serial {1}).' -f $script:Sensor.Name, $script:SensorSerial)
        }
        # Everything every time (about 30 ms a command), so every reading has the same freshness.
        # GP first: what other replies mean depends on whether the GPS has a position.
        $commands = @('GP', 'MA', 'CI', 'SQ', 'MP', 'AS', 'CF', 'MN', 'MV')
        if (-not $script:SensorSerial) { Read-SensorSerial }
        $answered = 0
        $missed = 0
        $gps = $null         # this round's GP reply
        $altitude = $null    # and its altitude
        foreach ($c in $commands) {
            $line = Invoke-SensorCommand $c
            if ($null -eq $line) {
                $missed++
                if ($answered -eq 0 -or $missed -ge 2) { break }   # it isn't answering: don't wait on every command
                continue
            }
            $answered++
            $missed = 0
            $script:LastAnswer = Get-Now
            $values = ConvertFrom-UranusReply $c $line
            if ($null -eq $values) { continue }
            $when = Get-Now
            if ($c -eq 'SQ') {
                $when = Get-SkyQualityTime $line
                if ($null -eq $when -or $values.Count -eq 0) { continue }
            }
            if ($c -eq 'GP') {
                $gps = $values
                $script:GpsClockSet = $values.ContainsKey('GpsTime')
                $script:GpsHasFix = $values['GpsFix'] -gt 0
            }
            if ($c -eq 'SQ' -and $values.ContainsKey('SkyQuality')) {
                $b = Get-CurrentBortle $values['SkyQuality']
                if ($null -ne $b) { $values['Bortle'] = $b }   # else the old one is removed below
            }
            if ($c -eq 'CI' -and $values.ContainsKey('CloudIndex')) { Add-CloudReading $values['CloudIndex'] }
            if ($c -eq 'MA') {
                if (-not $script:GpsHasFix) { $values.Remove('SeaLevelPressure') }
                $altitude = $values['Altitude']
            }
            if (-not $script:GpsClockSet) {
                # Without a date the sensor's moon values are wrong (it sent 99 % on a 92 % day).
                if ($c -eq 'MP') { continue }
                if ($c -eq 'AS') { $values.Remove('AsMoonPhase') }
            }
            Save-Reading $values $when
        }
        $script:GpsPosition = Confirm-GpsPosition $gps $altitude
        # No Bortle if the newest sky quality isn't a night sky, or once the sun is back: sky quality can
        # be hours old if it is measured rarely.
        if ($script:Readings.ContainsKey('Bortle') -and $null -eq (Get-CurrentBortle $script:Readings['SkyQuality'].V)) { $script:Readings.Remove('Bortle') }
        if ($answered -gt 0) {
            Set-Status ('Reading the Uranus on {0} (serial {1}).' -f $script:Sensor.Name, $script:SensorSerial)
            if ($missed -eq 0 -and ($SkyQualityMinutes -gt 0 -or $script:SkyOnce) -and (Get-Now) -ge $script:NextSkyQuality) {
                $r = Invoke-SensorCommand 'SQ:1'
                if ($r) {
                    $script:SkyOnce = $false
                    if ($null -eq $script:SkyStarted) { $script:SkyStarted = Get-Now }
                    $script:NextSkyQuality = (Get-Now) + 60 * $SkyQualityMinutes
                }
            }
            if ($script:Settings.SaveReadings -and (Get-Now) -ge $script:NextCsv) {
                $script:NextCsv = (Get-Now) + 60
                Write-CsvRow
            }
        }
        elseif ((Get-Now) - [math]::Max([double]$script:LastAnswer, $script:OpenedAt) -ge 30) {
            Set-Status ('The Uranus on {0} stopped answering. Reconnecting.' -f $script:Sensor.Name)
            Close-Sensor
        }
    }
    catch {
        Set-Status ('Lost the Uranus ({0}). Reconnecting.' -f $_.Exception.Message)
        Close-Sensor
    }
    finally { $script:NextPoll = (Get-Now) + $PollSeconds }
}

# ---------------------------------------------------------------- reading values for the devices

function Get-ReadingResult {
    # -> @{ Ok = $true; Value } or @{ Ok = $false; Error; Message }
    param([string]$Key)
    if (-not $script:Readings.ContainsKey($Key)) {
        return @{ Ok = $false; Error = 0x402; Message = 'No reading from the Uranus yet.' }
    }
    $r = $script:Readings[$Key]
    $age = (Get-Now) - $r.T
    $limit = $StaleLimit
    if ($Key -in @('SkyQuality', 'Lux', 'Nelm', 'RawFull', 'RawVisual', 'RawInfrared', 'Bortle')) { $limit += $SkyQualityMinutes * 60 }
    if ($age -gt $limit) {
        # "Value not set": NINA then shows no value. After any other error it keeps showing the last one.
        return @{ Ok = $false; Error = 0x402; Message = ('No current value: the last one is {0:N0} s old. {1}' -f $age, $script:SensorStatus) }
    }
    return @{ Ok = $true; Value = $r.V }
}

function Get-OcKey {
    # The reading behind a weather sensor: cloud cover is the average if that is turned on.
    param([string]$Name)
    if ($Name -eq 'CloudCover' -and $script:Settings.CloudAverageMinutes -gt 0) { return 'CloudAverage' }
    return $OcSensors[$Name].Key
}

$CsvColumns = [ordered]@{
    'Air temperature (deg C)' = 'Temperature'; 'Humidity (%)' = 'Humidity'; 'Dew point (deg C)' = 'DewPoint'; 'Pressure at the site (hPa)' = 'StationPressure'
    'Sky temperature (deg C)' = 'SkyTemperature'; 'Clear-sky difference (deg C)' = 'TempDifference'; 'Cloud cover now (%)' = 'CloudIndex'; 'Cloud cover average (%)' = 'CloudAverage'; 'Clear-sky level (deg C)' = 'SetCloudClearLimit'
    'Sky quality (mag/arcsec2)' = 'SkyQuality'; 'Bortle (estimate)' = 'Bortle'
}
function Write-CsvRow {
    # One line a minute; a file per night (noon to noon) and units. Never throws. Rows wait in memory
    # while the file can't be written, for example because it is open in Excel.
    $u = $script:Settings.Units
    $now = Get-Date
    $head = 'Time'
    $row = $now.ToString('yyyy-MM-dd HH:mm:ss', $Inv)
    foreach ($name in $CsvColumns.Keys) {
        $head += ',' + $(if ($u -eq 'Imperial') { $name.Replace('(deg C)', '(deg F)').Replace('(hPa)', '(inHg)') } else { $name })
        $r = Get-ReadingResult $CsvColumns[$name]
        $row += ',' + $(if ($r.Ok) { (ConvertTo-GaugeUnit $CsvColumns[$name] $r.Value $u).ToString($Inv) })
    }
    $file = Join-Path $CsvFolder ('Uranus-{0}{1}.csv' -f $now.AddHours(-12).ToString('yyyy-MM-dd', $Inv), $(if ($u -eq 'Imperial') { '-imperial' }))
    $script:CsvRows.Add(@{ File = $file; Head = $head; Row = $row })
    while ($script:CsvRows.Count -gt 4320) { $script:CsvRows.RemoveAt(0) }   # 3 days
    Write-CsvWaiting
}

function Write-CsvWaiting {
    # Each file by itself, so last night's file, still open in Excel, doesn't hold up tonight's.
    # -Last: the driver is ending, so rows for a file that is in use go into a second one.
    param([switch]$Last)
    $why = ''
    foreach ($file in @($script:CsvRows | ForEach-Object { $_.File } | Select-Object -Unique)) {
        $rows = @($script:CsvRows | Where-Object { $_.File -eq $file })
        $names = @($file)
        if ($Last) { $names += $file.Replace('.csv', '-more.csv') }
        foreach ($name in $names) {
            try {
                if (-not (Test-Path -LiteralPath $CsvFolder)) { New-Item -ItemType Directory -Force -Path $CsvFolder -ErrorAction Stop | Out-Null }
                $info = New-Object System.IO.FileInfo $name
                $text = if ($info.Exists -and $info.Length -gt 0) { '' } else { $rows[0].Head + "`r`n" }
                $text += (@($rows | ForEach-Object { $_.Row }) -join "`r`n") + "`r`n"
                [System.IO.File]::AppendAllText($name, $text)
                foreach ($r in $rows) { [void]$script:CsvRows.Remove($r) }
                break
            }
            catch { $why = $_.Exception.Message }
        }
    }
    if ($script:CsvRows.Count) {
        if (-not $script:CsvNoted) { Write-Log ('The readings could not be written to their file ({0}). Keeping them and trying again every minute.' -f $why); $script:CsvNoted = $true }
    }
    elseif ($script:CsvNoted) { Write-Log 'The readings are being written to their file again.'; $script:CsvNoted = $false }
}

function Get-GaugeResult {
    # Get-ReadingResult for a gauge; two gauges are about the driver, not a reading.
    param($Gauge)
    $age = $null
    if ($null -ne $script:LastAnswer) { $age = (Get-Now) - $script:LastAnswer }
    if ($Gauge.Key -eq 'DriverAnswering') {
        if ($null -ne $age -and $script:Sensor -and $age -le $FreshLimit) { return @{ Ok = $true; Value = 1.0 } }
        return @{ Ok = $true; Value = 0.0 }
    }
    if ($Gauge.Key -eq 'DriverAnswerAge') {
        if ($null -eq $age) { return @{ Ok = $false; Error = 0x402; Message = 'The Uranus has not answered yet.' } }
        return @{ Ok = $true; Value = [math]::Floor($age) }
    }
    $r = Get-ReadingResult $Gauge.Key
    if ($r.Ok) { $r.Value = ConvertTo-GaugeUnit $Gauge.Key $r.Value }
    return $r
}

# ---------------------------------------------------------------- Alpaca HTTP

$script:ServerTx = [uint32]0
$script:OcConnected = [bool]$Restarted   # NINA connects once: after a restart it would only get "not connected"
$script:SwConnected = [bool]$Restarted

function Get-NextServerTx {
    if ($script:ServerTx -ge [uint32]::MaxValue) { $script:ServerTx = [uint32]0 }
    $script:ServerTx = [uint32]($script:ServerTx + 1)
    return $script:ServerTx
}

function ConvertFrom-FormString {
    # Alpaca parameter names: any case in a GET address, exact case in a PUT body.
    param([string]$Text, [switch]$ExactCase)
    $h = @{}   # PowerShell's own hashtables ignore case
    if ($ExactCase) { $h = New-Object System.Collections.Hashtable ([System.StringComparer]::Ordinal) }
    if (-not $Text) { return $h }
    foreach ($pair in $Text.Split('&')) {
        if ($pair -eq '') { continue }
        $eq = $pair.IndexOf('=')
        if ($eq -lt 0) { $k = $pair; $v = '' } else { $k = $pair.Substring(0, $eq); $v = $pair.Substring($eq + 1) }
        $k = [System.Uri]::UnescapeDataString($k.Replace('+', ' '))
        $v = [System.Uri]::UnescapeDataString($v.Replace('+', ' '))
        if (-not $h.ContainsKey($k)) { $h[$k] = $v }
    }
    return $h
}

function New-HttpResult {
    param([int]$Status, [string]$ContentType, [string]$Body)
    return @{ Status = $Status; ContentType = $ContentType; Body = $Body }
}

function New-AlpacaResult {
    param($Params, $Value, [int]$ErrorNumber = 0, [string]$ErrorMessage = '', [switch]$NoValue)
    $ctx = 0
    $ctxText = $Params['ClientTransactionID']
    $parsed = [uint32]0
    if ($ctxText -and [uint32]::TryParse($ctxText, [ref]$parsed)) { $ctx = $parsed }
    $o = [ordered]@{}
    if (-not $NoValue -and $ErrorNumber -eq 0) { $o['Value'] = $Value }
    $o['ClientTransactionID'] = $ctx
    $o['ServerTransactionID'] = (Get-NextServerTx)
    $o['ErrorNumber'] = $ErrorNumber
    $o['ErrorMessage'] = $ErrorMessage
    return (New-HttpResult 200 'application/json; charset=utf-8' (ConvertTo-Json -InputObject $o -Compress -Depth 6))
}

function New-BadRequest { param([string]$Text) return (New-HttpResult 400 'text/plain; charset=utf-8' $Text) }

function Get-BoolParam {
    param($Params, [string]$Name)
    $t = $Params[$Name]
    if ($null -eq $t) { return $null }
    if ($t -ieq 'true') { return $true }
    if ($t -ieq 'false') { return $false }
    return $null
}

function Get-DeviceDescription {
    param([string]$Type)
    $serial = $script:SensorSerial
    if (-not $serial) { $serial = 'not read yet' }
    if ($Type -eq 'observingconditions') { return 'Pegasus Astro Uranus Meteo Sensor, serial ' + $serial }
    return 'Pegasus Astro Uranus Meteo Sensor, all other readings as read-only gauges, serial ' + $serial
}

function Invoke-CommonMethod {
    # Members every Alpaca device has. Returns $null if $Method isn't one of them.
    param([string]$Type, [string]$Method, [string]$Verb, $Params)
    $isOc = $Type -eq 'observingconditions'
    switch ($Method) {
        'connected' {
            if ($Verb -eq 'GET') {
                if ($isOc) { return New-AlpacaResult $Params $script:OcConnected } else { return New-AlpacaResult $Params $script:SwConnected }
            }
            $b = Get-BoolParam $Params 'Connected'
            if ($null -eq $b) { return New-BadRequest 'Connected must be true or false.' }
            if ($b -and -not $script:Sensor) {
                Invoke-Poll
                if (-not $script:Sensor) {
                    return New-AlpacaResult $Params $null 0x407 ('Cannot connect: ' + $script:SensorStatus) -NoValue
                }
            }
            if ($isOc) { $script:OcConnected = $b }
            else {
                # Not when it is connected already: another program did that and still has the old names.
                $changed = $b -ne $script:SwConnected
                $script:SwConnected = $b
                if ($changed -and $script:GaugeUnits -ne $script:Settings.Units) { Set-GaugeUnit $script:Settings.Units }
            }
            return New-AlpacaResult $Params $null -NoValue
        }
        'description' { if ($Verb -eq 'GET') { return New-AlpacaResult $Params (Get-DeviceDescription $Type) } }
        'driverinfo' { if ($Verb -eq 'GET') { return New-AlpacaResult $Params ('Uranus Alpaca driver (unofficial, UranusAlpaca.ps1) for the Pegasus Astro Uranus Meteo Sensor. Starts sky-quality measurements every {0} min; changes the sensor''s settings only from its settings page.' -f $SkyQualityMinutes) } }
        'driverversion' { if ($Verb -eq 'GET') { return New-AlpacaResult $Params $DriverVersion } }
        'interfaceversion' { if ($Verb -eq 'GET') { if ($isOc) { return New-AlpacaResult $Params 1 } else { return New-AlpacaResult $Params 2 } } }
        'name' { if ($Verb -eq 'GET') { if ($isOc) { return New-AlpacaResult $Params 'Uranus Meteo' } else { return New-AlpacaResult $Params 'Uranus Meteo gauges' } } }
        'supportedactions' { if ($Verb -eq 'GET') { return New-AlpacaResult $Params @() } }
        'action' {
            if ($Verb -eq 'PUT') { return New-AlpacaResult $Params $null 0x40C ('Action "{0}" is not supported.' -f $Params['Action']) -NoValue }
        }
        { $_ -in 'commandblind', 'commandbool', 'commandstring' } {
            if ($Verb -eq 'PUT') { return New-AlpacaResult $Params $null 0x400 'Raw commands are not supported.' -NoValue }
        }
        default { return $null }
    }
    return New-BadRequest ('{0} does not accept {1}.' -f $Method, $Verb)
}

function Test-ConnectedOrError {
    param([string]$Type, $Params)
    $c = $script:SwConnected
    if ($Type -eq 'observingconditions') { $c = $script:OcConnected }
    if ($c) { return $null }
    return New-AlpacaResult $Params $null 0x407 'Not connected. Set Connected to true first.' -NoValue
}

function Invoke-OcMethod {
    param([string]$Method, [string]$Verb, $Params)
    $sensorNames = @($OcSensors.Keys) + $OcNotImplemented
    if ($Method -eq 'sensordescription' -or $Method -eq 'timesincelastupdate') {
        if ($Verb -ne 'GET') { return New-BadRequest ('{0} needs GET.' -f $Method) }
        if (-not $Params.ContainsKey('SensorName')) { return New-BadRequest 'SensorName is missing.' }
        $sn = $Params['SensorName']
        if ($Method -eq 'timesincelastupdate') {
            $nc = Test-ConnectedOrError 'observingconditions' $Params; if ($nc) { return $nc }
        }
        if ($sn -eq '' -and $Method -eq 'timesincelastupdate') {
            $newest = -1.0
            foreach ($s in $OcSensors.Values) {
                if ($script:Readings.ContainsKey($s.Key) -and $script:Readings[$s.Key].T -gt $newest) { $newest = $script:Readings[$s.Key].T }
            }
            if ($newest -lt 0) { return New-AlpacaResult $Params $null 0x402 'No reading from the Uranus yet.' -NoValue }
            return New-AlpacaResult $Params ([math]::Round((Get-Now) - $newest, 2))
        }
        $match = $sensorNames | Where-Object { $_ -ieq $sn } | Select-Object -First 1
        if (-not $match) { return New-AlpacaResult $Params $null 0x401 ('"{0}" is not an Observing Conditions sensor name.' -f $sn) -NoValue }
        if ($match -in $OcNotImplemented) { return New-AlpacaResult $Params $null 0x400 ('The Uranus has no {0} sensor.' -f $match) -NoValue }
        $def = $OcSensors[$match]
        if ($Method -eq 'sensordescription') {
            $desc = $def.Desc
            if ($match -eq 'CloudCover' -and $script:Settings.CloudAverageMinutes -gt 0) { $desc += ', average of the last {0} min' -f $script:Settings.CloudAverageMinutes }
            return New-AlpacaResult $Params $desc
        }
        if (-not $script:Readings.ContainsKey($def.Key)) { return New-AlpacaResult $Params $null 0x402 'No reading from the Uranus yet.' -NoValue }
        return New-AlpacaResult $Params ([math]::Round((Get-Now) - $script:Readings[$def.Key].T, 2))
    }
    if ($Method -eq 'averageperiod') {
        if ($Verb -eq 'GET') {
            $nc = Test-ConnectedOrError 'observingconditions' $Params; if ($nc) { return $nc }
            return New-AlpacaResult $Params 0.0
        }
        if (-not $Params.ContainsKey('AveragePeriod')) { return New-BadRequest 'AveragePeriod is missing.' }
        $d = 0.0
        if (-not [double]::TryParse($Params['AveragePeriod'], [System.Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { return New-BadRequest 'AveragePeriod must be a number.' }
        $nc = Test-ConnectedOrError 'observingconditions' $Params; if ($nc) { return $nc }
        if ($d -ne 0) { return New-AlpacaResult $Params $null 0x401 'The Uranus gives current readings only: AveragePeriod must be 0.' -NoValue }
        return New-AlpacaResult $Params $null -NoValue
    }
    if ($Method -eq 'refresh') {
        if ($Verb -ne 'PUT') { return New-BadRequest 'refresh needs PUT.' }
        $nc = Test-ConnectedOrError 'observingconditions' $Params; if ($nc) { return $nc }
        Invoke-Poll
        return New-AlpacaResult $Params $null -NoValue
    }
    $prop = $sensorNames | Where-Object { $_ -ieq $Method } | Select-Object -First 1
    if ($prop) {
        if ($Verb -ne 'GET') { return New-BadRequest ('{0} needs GET.' -f $Method) }
        $nc = Test-ConnectedOrError 'observingconditions' $Params; if ($nc) { return $nc }
        if ($prop -in $OcNotImplemented) { return New-AlpacaResult $Params $null 0x400 ('The Uranus has no {0} sensor.' -f $prop) -NoValue }
        $r = Get-ReadingResult (Get-OcKey $prop)
        if ($r.Ok) { return New-AlpacaResult $Params $r.Value }
        return New-AlpacaResult $Params $null $r.Error $r.Message -NoValue
    }
    return $null
}

function Get-GaugeId {
    # -> @{ Id } or @{ Bad = http result } or @{ Err = alpaca result }
    param($Params)
    if (-not $Params.ContainsKey('Id')) { return @{ Bad = (New-BadRequest 'Id is missing.') } }
    $id = 0
    if (-not [int]::TryParse($Params['Id'], [System.Globalization.NumberStyles]::Integer, $Inv, [ref]$id)) { return @{ Bad = (New-BadRequest 'Id must be a whole number.') } }
    if ($id -lt 0 -or $id -ge $Gauges.Count) {
        return @{ Err = (New-AlpacaResult $Params $null 0x401 ('Id {0} is out of range 0 to {1}.' -f $id, ($Gauges.Count - 1)) -NoValue) }
    }
    return @{ Id = $id }
}

function Invoke-SwitchMethod {
    param([string]$Method, [string]$Verb, $Params)
    $getters = @('maxswitch', 'canwrite', 'getswitch', 'getswitchdescription', 'getswitchname', 'getswitchvalue', 'minswitchvalue', 'maxswitchvalue', 'switchstep')
    $setters = @('setswitch', 'setswitchvalue', 'setswitchname')
    if ($Method -in $getters) {
        if ($Verb -ne 'GET') { return New-BadRequest ('{0} needs GET.' -f $Method) }
        if ($Method -eq 'maxswitch') {
            $nc = Test-ConnectedOrError 'switch' $Params; if ($nc) { return $nc }
            return New-AlpacaResult $Params $Gauges.Count
        }
        $g = Get-GaugeId $Params
        if ($g.Bad) { return $g.Bad }
        $nc = Test-ConnectedOrError 'switch' $Params; if ($nc) { return $nc }
        if ($g.Err) { return $g.Err }
        $gauge = $Gauges[$g.Id]
        switch ($Method) {
            'canwrite' { return New-AlpacaResult $Params $false }
            'getswitchname' { return New-AlpacaResult $Params $gauge.Name }
            'getswitchdescription' { return New-AlpacaResult $Params $gauge.Desc }
            'minswitchvalue' { return New-AlpacaResult $Params $gauge.Min }
            'maxswitchvalue' { return New-AlpacaResult $Params $gauge.Max }
            'switchstep' { return New-AlpacaResult $Params $gauge.Step }
            default {
                # No reading = -9999, never an error: NINA refuses the whole Switch if one gauge
                # gives an error while connecting, and later keeps showing that gauge's old value.
                $r = Get-GaugeResult $gauge
                $v = $NoValue
                if ($r.Ok) { $v = $r.Value }
                if ($Method -eq 'getswitchvalue') { return New-AlpacaResult $Params $v }
                return New-AlpacaResult $Params ($v -ne $gauge.Min)
            }
        }
    }
    if ($Method -in $setters) {
        if ($Verb -ne 'PUT') { return New-BadRequest ('{0} needs PUT.' -f $Method) }
        $g = Get-GaugeId $Params
        if ($g.Bad) { return $g.Bad }
        if ($Method -eq 'setswitch' -and $null -eq (Get-BoolParam $Params 'State')) { return New-BadRequest 'State must be true or false.' }
        if ($Method -eq 'setswitchvalue') {
            $d = 0.0
            if (-not [double]::TryParse([string]$Params['Value'], [System.Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { return New-BadRequest 'Value must be a number.' }
        }
        if ($Method -eq 'setswitchname' -and -not $Params.ContainsKey('Name')) { return New-BadRequest 'Name is missing.' }
        $nc = Test-ConnectedOrError 'switch' $Params; if ($nc) { return $nc }
        if ($g.Err) { return $g.Err }
        return New-AlpacaResult $Params $null 0x400 'These gauges are read-only.' -NoValue
    }
    return $null
}

function ConvertTo-HtmlText { param([string]$Text) return [System.Net.WebUtility]::HtmlEncode($Text) }

# ---------------------------------------------------------------- GPS position for other programs (gpsd protocol)

$MaxGpsClients = 8
$script:GpsClients = New-Object System.Collections.Generic.List[object]
$script:GpsPortNoted = $false
$script:GpsProblem = ''      # why the GPS port isn't open

function Get-GpsPosition {
    # The last confirmed position, or @{ Mode = 0 } if the sensor hasn't answered for a while
    if ($null -eq $script:GpsPosition -or (Get-Now) - $script:GpsPosition.T -gt $StaleLimit) { return @{ Mode = 0 } }
    return $script:GpsPosition
}

function Get-GpsReport {
    # The position as gpsd's TPV report. No time: it isn't known if the sensor's time depends on its time
    # zone setting, and some programs set the PC's clock from it.
    $p = Get-GpsPosition
    $o = [ordered]@{ class = 'TPV'; device = 'uranus'; mode = [int]$p.Mode }
    if ($p.Mode -ge 2) { $o.lat = $p.Lat; $o.lon = $p.Lon }
    if ($p.Mode -ge 3) { $o.altMSL = $p.Alt; $o.alt = $p.Alt }
    return $o
}

function Send-GpsLine {
    # $false = the program doesn't take it or is gone. Never waits.
    param($C, $Report)
    try {
        if (-not $C.Client.Client.Poll(0, [System.Net.Sockets.SelectMode]::SelectWrite)) { return $false }
        $bytes = [System.Text.Encoding]::ASCII.GetBytes((ConvertTo-Json -InputObject $Report -Depth 4 -Compress) + "`r`n")
        $C.Client.GetStream().Write($bytes, 0, $bytes.Length)
        return $true
    }
    catch { return $false }
}

function Get-GpsAnswer {
    # One gpsd command -> the reports to send back
    param($C, [string]$Name, [string]$Json)
    $devices = [ordered]@{ class = 'DEVICES'; devices = @([ordered]@{ class = 'DEVICE'; path = 'uranus'; driver = 'Uranus Meteo' }) }
    switch -CaseSensitive ($Name) {
        'VERSION' { [ordered]@{ class = 'VERSION'; release = "uranus-$DriverVersion"; rev = $DriverVersion; proto_major = 3; proto_minor = 14 } }
        'DEVICES' { $devices }
        'POLL' { [ordered]@{ class = 'POLL'; active = 1; tpv = @(Get-GpsReport); sky = @() } }
        'WATCH' {
            if ($Json) { $C.Watch = $Json -notmatch '"enable"\s*:\s*false' }
            $devices
            [ordered]@{ class = 'WATCH'; enable = [bool]$C.Watch; json = $true }
            if ($C.Watch) { Get-GpsReport }
        }
        default { [ordered]@{ class = 'ERROR'; message = 'Unrecognized request' } }
    }
}

function Step-GpsClient {
    # Takes what the program has sent and answers. Never waits. $true = done with it.
    param($C)
    try {
        $sock = $C.Client.Client
        $n = [math]::Min($sock.Available, 4096)
        if ($n -le 0 -and $C.Text -notmatch '[\n;]') {
            if ($sock.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $sock.Available -eq 0) { return $true }   # it hung up
            return (-not $C.Watch -and (Get-Now) - $C.Since -gt 60)
        }
        if ($n -gt 0) {
            $buf = New-Object byte[] $n
            $n = $C.Client.GetStream().Read($buf, 0, $n)
            $C.Text += [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
            $C.Since = Get-Now
        }
        # A web page in a browser on this PC must not get the position.
        if ($C.Text -match '^(GET|POST|PUT|HEAD|OPTIONS|DELETE|PATCH|CONNECT) ') { return $true }
        # A few at a time: NINA's requests are served in between.
        for ($i = 0; $i -lt 8 -and $C.Text -match '^([^\n;]*)[\n;]'; $i++) {
            $line = $Matches[1].Trim()
            $C.Text = $C.Text.Substring($Matches[0].Length)
            if ($line -eq '') { continue }
            $name = ''; $json = ''
            if ($line -match '^\?([A-Z]+)\s*(?:=\s*(.*))?$') { $name = $Matches[1]; $json = [string]$Matches[2] }
            foreach ($report in @(Get-GpsAnswer $C $name $json)) { if (-not (Send-GpsLine $C $report)) { return $true } }
        }
        return ($C.Text.Length -gt 4096)
    }
    catch { return $true }
}

function Remove-GpsClient {
    param($C)
    [void]$script:GpsClients.Remove($C)
    try { $C.Client.Close() } catch { }
}

function Close-GpsClients { foreach ($c in $script:GpsClients.ToArray()) { Remove-GpsClient $c } }

function Send-GpsUpdate {
    # A new position report for every program that asked to be kept informed
    $watching = @($script:GpsClients.ToArray() | Where-Object { $_.Watch })
    if (-not $watching.Count) { return }
    $report = Get-GpsReport
    foreach ($c in $watching) { if (-not (Send-GpsLine $c $report)) { Remove-GpsClient $c } }
}

function Open-GpsServer {
    # -> the listener, or $null if it is off or another program has the port
    if ($GpsPort -eq 0) { return $null }
    $l = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), $GpsPort
    try {
        if ($GpsPort -eq $Port) { throw 'it is the same as -Port' }
        if (Test-PortTaken ([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) $GpsPort) { throw 'another program uses it' }
        $l.Start()
        $script:GpsProblem = ''
        if ($script:GpsPortNoted) { Write-Log ('The GPS port {0} is free now. The GPS position can be read there.' -f $GpsPort); $script:GpsPortNoted = $false }
        return $l
    }
    catch {
        $script:GpsProblem = 'NINA can''t read it now: port {0} could not be opened ({1}). The driver tries again every minute; or install it again with another -GpsPort.' -f $GpsPort, $_.Exception.Message
        if (-not $script:GpsPortNoted) { Write-Log ('The GPS position can''t be read by NINA: port {0} could not be opened ({1}). Trying again every minute; everything else works.' -f $GpsPort, $_.Exception.Message); $script:GpsPortNoted = $true }
        return $null
    }
}

# ---------------------------------------------------------------- settings page

$SetupToken = [guid]::NewGuid().ToString('N')   # only a page this driver made can change settings
$script:PortsSeen = $null
$script:PortsSeenAt = 0.0
$script:SetupNote = $null                       # @{ Ok; Lines } shown once on the next page

function Get-SensorNumber {
    # The sensor's own settings as it last sent them: id -> whole number
    $h = @{}
    foreach ($id in $SensorSettings.Keys) {
        $def = $SensorSettings[$id]
        if ($script:Readings.ContainsKey($def.Key)) { $h[$id] = [int][math]::Round($script:Readings[$def.Key].V * $def.Scale) }
    }
    return $h
}

function Get-OriginalProblem {
    param([string]$State)
    if ($State -eq 'locked') { return ('Another program has {0} open. Close it and try again.' -f $OriginalFile) }
    return ('The file with the sensor''s original values is damaged: {0}. To go on without them, delete that file; the values the sensor has at the next change then count as its original ones.' -f $OriginalFile)
}

function Get-OriginalNumber {
    # The sensor's settings before this driver first changed one: id -> whole number. Throws if the file
    # is there but can't be read.
    $f = Read-JsonFile $OriginalFile
    if ($f.State -in 'bad', 'locked') { throw (Get-OriginalProblem $f.State) }
    $h = @{}
    $o = $f.Values['serial ' + $script:SensorSerial]
    if ($o) { foreach ($id in $SensorSettings.Keys) { if ($null -ne $o.$id) { $h[$id] = [int]$o.$id } } }
    return $h
}

function Save-OriginalNumber {
    # Remembers the sensor's settings before the first change. Throws if that isn't possible.
    param([hashtable]$Now)
    $f = Read-JsonFile $OriginalFile
    if ($f.State -in 'bad', 'locked') { throw (Get-OriginalProblem $f.State) }
    $name = 'serial ' + $script:SensorSerial
    if ($f.Values.ContainsKey($name)) { return }
    $f.Values[$name] = $Now
    Write-JsonFile $OriginalFile $f.Values
}

function Set-SensorNumber {
    # Sends settings to the sensor and reads them back. Never throws. -> @{ Refused; Unsure } = labels of
    # those it didn't take, and of those that couldn't be read back. NINA's requests wait meanwhile, so
    # it doesn't wait long for answers: only the values read back count.
    param([hashtable]$Want)
    $before = Get-SensorNumber
    $left = @($SensorSettings.Keys | Where-Object { $Want.ContainsKey($_) })
    foreach ($id in $left) { Write-Log ('Changing the sensor''s {0}: {1} -> {2} (command {3}).' -f $SensorSettings[$id].Label.ToLowerInvariant(), $before[$id], $Want[$id], $SensorSettings[$id].Command) }
    $readBack = $false
    $wait = 500
    try {
        # Pegasus's document isn't clear on whether a ":" ends the command, so try both ways.
        foreach ($end in '', ':') {
            foreach ($id in $left) {
                if ($null -eq (Invoke-SensorCommand ('{0}:{1}{2}' -f $SensorSettings[$id].Command, $Want[$id], $end) $wait)) { $wait = 150 }
            }
            $readBack = $false
            $line = Invoke-SensorCommand 'CF' 1000
            $values = $null
            if ($line) { $values = ConvertFrom-UranusReply 'CF' $line }
            if (-not $values) { break }
            $readBack = $true
            Save-Reading $values (Get-Now)
            $now = Get-SensorNumber
            $left = @($left | Where-Object { $now[$_] -ne $Want[$_] })
            if (-not $left.Count) { break }
        }
    }
    catch {
        $readBack = $false
        Set-Status ('Lost the Uranus ({0}). Reconnecting.' -f $_.Exception.Message)
        Close-Sensor
    }
    finally {
        # Readings made with the old values are no longer right.
        if ($Want.ContainsKey('clear') -or $Want.ContainsKey('temp')) { $script:CloudHistory.Clear(); $script:Readings.Remove('CloudAverage') }
        if ($Want.ContainsKey('sky')) {
            foreach ($k in 'SkyQuality', 'Nelm', 'Bortle') { $script:Readings.Remove($k) }
            $script:LastSkyLine = ''
            $script:SkyStarted = $null
            $script:NextSkyQuality = Get-Now
            $script:SkyOnce = $true
        }
    }
    $labels = @($left | ForEach-Object { $SensorSettings[$_].Label })
    if (-not $labels.Count) { Write-Log 'The sensor has the new values (read back).'; return @{ Refused = @(); Unsure = @() } }
    if ($readBack) { Write-Log ('The sensor did not take: {0}.' -f ($labels -join ', ')); return @{ Refused = $labels; Unsure = @() } }
    Write-Log ('Could not read back from the sensor: {0}.' -f ($labels -join ', '))
    return @{ Refused = @(); Unsure = $labels }
}

function Get-FormValue {
    # The driver's own settings as the form has them
    $s = $script:Settings
    return @{ units = $s.Units; poll = [string]$s.PollSeconds; skymin = [string]$s.SkyQualityMinutes; avg = [string]$s.CloudAverageMinutes; com = $s.ComPort; csv = [string][int]$s.SaveReadings }
}

function Save-SetupForm {
    # The form of the settings page -> @{ Errors = list; Notes = list }. With errors, nothing was changed.
    param([hashtable]$Form)
    $errors = @(); $notes = @(); $rounded = @()
    $new = $script:Settings.Clone()
    $want = @{}
    switch ($Form['do']) {
        'defaults' { $new = $DefaultSettings.Clone() }
        'original' {
            try { $orig = Get-OriginalNumber } catch { return @{ Errors = @($_.Exception.Message); Notes = @() } }
            if (-not $orig.Count) { return @{ Errors = @('Nothing to restore: the settings kept in this sensor were never changed here.'); Notes = @() } }
            $now = Get-SensorNumber
            foreach ($id in $orig.Keys) { if ($now[$id] -ne $orig[$id]) { $want[$id] = $orig[$id] } }
            if (-not $want.Count) { return @{ Errors = @(); Notes = @('The sensor already has its original values.') } }
        }
        'save' {
            $shown = ConvertTo-Setting 'Units' $Form['shown']
            if ($null -eq $shown) { $shown = $script:Settings.Units }
            # A box that wasn't changed on this page keeps the present setting: another page may have changed it.
            $now = Get-FormValue
            foreach ($k in $now.Keys) {
                $typed = if ($k -eq 'csv') { [string][int]$Form.ContainsKey('csv') } else { [string]$Form[$k] }
                if ($Form.ContainsKey('was_' + $k) -and $typed -ceq $Form['was_' + $k]) { if ($k -ne 'csv') { $Form[$k] = $now[$k] } elseif ($now[$k] -eq '1') { $Form['csv'] = 'on' } else { $Form.Remove('csv') } }
            }
            $new.Units = ConvertTo-Setting 'Units' $Form['units']
            if ($null -eq $new.Units) { $errors += 'Units: pick metric or imperial.' }
            foreach ($f in @(@('poll', 'PollSeconds', 'Read the sensor every'), @('skymin', 'SkyQualityMinutes', 'Measure sky quality every'), @('avg', 'CloudAverageMinutes', 'Average the cloud cover over'))) {
                $new[$f[1]] = ConvertTo-Setting $f[1] $Form[$f[0]]
                if ($null -eq $new[$f[1]]) { $errors += '{0}: type a whole number from {1} to {2}.' -f $f[2], $SettingRanges[$f[1]][0], $SettingRanges[$f[1]][1] }
            }
            $new.SaveReadings = $Form.ContainsKey('csv')
            $new.ComPort = ConvertTo-Setting 'ComPort' $Form['com']
            # Only a Uranus's own port: opening another one could disturb what is on it, such as the mount.
            if ($null -eq $new.ComPort -or ($new.ComPort -and $new.ComPort -ne $script:Settings.ComPort -and $new.ComPort -notin @(Get-UranusComPort))) { $errors += 'COM port: no Uranus is on {0}.' -f $Form['com'] }
            foreach ($id in $SensorSettings.Keys) {
                $was = 0
                if (-not $Form.ContainsKey($id) -or -not [int]::TryParse([string]$Form['was_' + $id], [ref]$was)) { continue }
                $def = $SensorSettings[$id]
                $n = ConvertTo-SensorNumber $id $Form[$id] $shown
                if ($null -ne $n) {
                    # The sensor keeps whole degrees C, whole % or hundredths: say so if that isn't what was typed.
                    $kept = ConvertFrom-SensorNumber $id $n $shown
                    if ([math]::Abs([double]::Parse($kept, $Inv) - [double]::Parse($Form[$id].Trim(), $Inv)) -gt 0.0051) { 
                        $unit = switch ($id) { 'hum' { ' %' } 'sky' { '' } default { ' ' + [char]0xB0 + $(if ($shown -eq 'Imperial') { 'F' } else { 'C' }) } }
                        $rounded += '{0}: {1}{3} became {2}{3}, the nearest value the sensor can keep.' -f $def.Label, $Form[$id].Trim(), $kept, $unit
                    }
                }
                if ($n -eq $was) { continue }   # not touched on the page
                if ($null -eq $n -or $n -lt $def.Min * $def.Scale -or $n -gt $def.Max * $def.Scale) {
                    $errors += '{0}: type a number from {1} to {2}.' -f $def.Label, (ConvertFrom-SensorNumber $id ([int]($def.Min * $def.Scale)) $shown), (ConvertFrom-SensorNumber $id ([int]($def.Max * $def.Scale)) $shown)
                }
                else { $want[$id] = $n }
            }
        }
        default { return @{ Errors = @('Unknown button.'); Notes = @() } }
    }
    if ($errors.Count) { return @{ Errors = $errors; Notes = @() } }
    if ($script:SettingsLocked) { return @{ Errors = @(('Another program has {0} open, so nothing was saved. Close it and try again.' -f $SettingsFile)); Notes = @() } }

    if ($want.Count) {
        if (-not $script:Sensor) { return @{ Errors = @('The sensor is not connected, so its own settings can''t be changed now. Nothing was saved.'); Notes = @() } }
        $now = Get-SensorNumber
        # Without its serial number the original values could be kept under the wrong sensor.
        if ($now.Count -lt $SensorSettings.Count -or -not $script:SensorSerial) { return @{ Errors = @('The sensor has not sent its present settings yet. Nothing was saved; try again in a few seconds.'); Notes = @() } }
        try { Save-OriginalNumber $now }
        catch { return @{ Errors = @('The sensor''s present values could not be kept for later, so nothing was changed. ' + $_.Exception.Message); Notes = @() } }
    }
    $old = $script:Settings
    if (-not $script:SwConnected) { $new.GaugeUnits = $new.Units } else { $new.GaugeUnits = $script:GaugeUnits }
    try { Save-Setting $new }
    catch { return @{ Errors = @('The settings could not be saved. ' + $_.Exception.Message); Notes = @() } }

    $sent = @{ Refused = @(); Unsure = @() }
    if ($want.Count) { $sent = Set-SensorNumber $want }
    $script:Settings = $new
    Set-DriverOption
    if ($new.ComPort -ne $old.ComPort) { Close-Sensor }
    if (-not $script:SwConnected) { Set-GaugeUnit $new.Units }
    if ($new.SkyQualityMinutes -ne $old.SkyQualityMinutes) { $script:NextSkyQuality = Get-Now }   # the last one may be too old for the new interval
    $script:NextPoll = Get-Now
    if ($new.SaveReadings -and -not $old.SaveReadings) { $script:NextCsv = 0.0 }
    Update-CloudAverage
    Write-Log ('Settings saved: {0}, read every {1} s, sky quality every {2} min, cloud average {3} min, readings file {4}, COM port {5}.' -f $new.Units, $new.PollSeconds, $new.SkyQualityMinutes, $new.CloudAverageMinutes, $(if ($new.SaveReadings) { 'on' } else { 'off' }), $(if ($new.ComPort) { $new.ComPort } else { 'automatic' }))
    if ($sent.Refused.Count) { return @{ Errors = @('The sensor did not take: ' + ($sent.Refused -join ', ') + '. The other settings were saved.'); Notes = @(); Saved = $true } }
    if ($sent.Unsure.Count) { return @{ Errors = @('Not confirmed: ' + ($sent.Unsure -join ', ') + '. The sensor stopped answering while it was being changed. When it is back, open this page again and check the values. The other settings were saved.'); Notes = @(); Saved = $true } }
    $notes += 'Saved.'
    $notes += $rounded
    return @{ Errors = @(); Notes = $notes }
}

function Format-Reading {
    # A reading as text for the page, in these units ('-' = no current value)
    param([string]$Key, [string]$Format, [string]$Unit, [string]$To)
    $r = Get-ReadingResult $Key
    if (-not $r.Ok) { return '-' }
    return (ConvertTo-GaugeUnit $Key $r.Value $To).ToString($Format, $Inv) + $Unit
}

function Format-GpsPosition {
    param([string]$To)
    $p = Get-GpsPosition
    if ($p.Mode -eq 0) { return '-' }
    if ($p.Mode -eq 1) { return 'No position yet. The sensor needs a clear view of the sky.' }
    $d = [string][char]0xB0
    $x = '{0}{1} {2}, {3}{1} {4}' -f [math]::Abs($p.Lat).ToString('0.0000', $Inv), $d, $(if ($p.Lat -lt 0) { 'South' } else { 'North' }), [math]::Abs($p.Lon).ToString('0.0000', $Inv), $(if ($p.Lon -lt 0) { 'West' } else { 'East' })
    if ($p.Mode -lt 3) { return $x + ', altitude not known yet' }
    return $x + $(if ($To -eq 'Imperial') { ', {0} ft' -f (ConvertTo-GaugeUnit 'Altitude' $p.Alt $To).ToString('0', $Inv) } else { ', {0} m' -f $p.Alt.ToString('0', $Inv) })
}

function Get-LiveValue {
    # What the page refreshes by itself: element id -> plain text
    param([string]$To)
    $deg = [string][char]0xB0 + $(if ($To -eq 'Imperial') { 'F' } else { 'C' })
    $imp = $To -eq 'Imperial'
    $o = [ordered]@{
        status = $script:SensorStatus
        answering = ((Get-GaugeResult @{ Key = 'DriverAnswering' }).Value -eq 1)
        temp = Format-Reading 'Temperature' '0.0' (' ' + $deg) $To
        hum = Format-Reading 'Humidity' '0' ' %' $To
        dew = Format-Reading 'DewPoint' '0.0' (' ' + $deg) $To
        pres = Format-Reading 'StationPressure' $(if ($imp) { '0.00' } else { '0.0' }) $(if ($imp) { ' inHg' } else { ' hPa' }) $To
        cloud = Format-Reading (Get-OcKey 'CloudCover') '0.#' ' %' $To
        diff = Format-Reading 'TempDifference' '0.0' (' ' + $deg) $To
        sky = Format-Reading 'SkyQuality' '0.00' (' mag/arcsec' + [char]0xB2) $To
        bortle = Format-Reading 'Bortle' '0.#' '' $To
        cloudname = $(if ($script:Settings.CloudAverageMinutes -gt 0) { 'Cloud cover, {0} min average' -f $script:Settings.CloudAverageMinutes } else { 'Cloud cover' })
        position = $script:Readings.ContainsKey('Latitude')
        gps = Format-GpsPosition $To
        clearnow = ''
        clearnote = 'There is no reading right now.'
    }
    if ($o.bortle -eq '8') { $o.bortle = '8 or 9' }
    $r = Get-ReadingResult 'TempDifference'
    if ($r.Ok) {
        $n = Get-ClearSkyNumber $r.Value
        if ($null -ne $n) { $o.clearnow = ConvertFrom-SensorNumber 'clear' $n $To; $o.clearnote = 'Filled in from the sky right now. Click Save to keep it.' }
        else { $o.clearnote = 'The clear-sky difference is only {0}. That is not a clear sky, or the sensor can''t see it.' -f $o.diff }
    }
    return $o
}

function Get-SetupPage {
    # $Form, $Errors: a form that wasn't accepted is shown again as it was filled in.
    param([hashtable]$Form = $null, [string[]]$Errors = @())
    $h = { param($x) ConvertTo-HtmlText ([string]$x) }
    $s = $script:Settings
    $u = $s.Units
    if ($Form -and (ConvertTo-Setting 'Units' $Form['shown'])) { $u = ConvertTo-Setting 'Units' $Form['shown'] }
    $deg = if ($u -eq 'Imperial') { '&deg;F' } else { '&deg;C' }
    $live = Get-LiveValue $u
    $val = { param($name, $now) if ($Form) { & $h $Form[$name] } else { & $h $now } }
    $units = if ($Form) { ConvertTo-Setting 'Units' $Form['units'] } else { $s.Units }
    $csv = if ($Form) { $Form.ContainsKey('csv') } else { $s.SaveReadings }
    $com = if ($Form) { [string]$Form['com'] } else { $s.ComPort }
    $note = $script:SetupNote
    $script:SetupNote = $null
    if ($Errors.Count) { $note = @{ Ok = $false; Lines = $Errors } }

    $b = New-Object System.Text.StringBuilder
    $add = { param($x) [void]$b.Append($x).Append("`n") }
    & $add @'
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Uranus settings</title><style>
:root{color-scheme:light dark;--bg:#f4f5f7;--card:#fff;--fg:#1c2430;--dim:#5a6575;--line:#d5dae1;--go:#1f5fbf;--ok:#1b7f3b;--bad:#b3261e;--link:#1f5fbf}
@media(prefers-color-scheme:dark){:root{--bg:#14181f;--card:#1d232d;--fg:#e4e8ee;--dim:#9aa5b4;--line:#353e4c;--go:#3d7edb;--ok:#5cc27c;--bad:#ff8a80;--link:#7fb0f5}}
body{font:15px/1.45 "Segoe UI",Arial,sans-serif;background:var(--bg);color:var(--fg);margin:0 auto;padding:20px;max-width:760px}
h1{font-size:22px;margin:0 0 2px}h2{font-size:16px;margin:0 0 10px}p{margin:4px 0}.dim{color:var(--dim);font-size:13px}
.card{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:14px 16px;margin:14px 0}
.now{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px 16px}.now b{display:block;font-size:18px;font-weight:600}.now span{color:var(--dim);font-size:13px}
.row{display:grid;grid-template-columns:220px 1fr;gap:4px 14px;padding:9px 0;border-top:1px solid var(--line)}.row:first-of-type{border-top:0}
.row>label,.row>span{padding-top:4px}input[type=number]{width:90px}input,select,button{font:inherit;padding:4px 8px}
.row label.pick{margin-right:16px}button{border:1px solid var(--line);border-radius:6px;background:var(--card);color:var(--fg);cursor:pointer}button:disabled{opacity:.45;cursor:default}.dim{overflow-wrap:anywhere}
button.main{background:var(--go);border-color:var(--go);color:#fff;padding:7px 26px;font-weight:600}
.note{border-left:4px solid var(--ok)}.note.bad{border-color:var(--bad)}.dot{display:inline-block;width:10px;height:10px;border-radius:5px;background:var(--bad);margin-right:7px}.dot.on{background:var(--ok)}
table{border-collapse:collapse;font-size:13px}td{padding:2px 14px 2px 0}
@media(max-width:560px){.row{grid-template-columns:1fr}}
</style></head><body>
'@
    & $add ('<div style="display:flex;justify-content:space-between;align-items:baseline"><h1>Uranus Meteo</h1><a href="/setup/charts" style="color:var(--link)">Charts</a></div><p><span id="dot" class="dot{0}"></span><span id="status">{1}</span></p>' -f $(if ($live.answering) { ' on' }), (& $h $live.status))
    if ($note) { & $add ('<div class="card note{0}" id="note" role="status">{1}</div>' -f $(if (-not $note.Ok) { ' bad' }), (($note.Lines | ForEach-Object { '<p>' + (& $h $_) + '</p>' }) -join '')) }
    & $add '<div class="card"><h2>Right now</h2><div class="now">'
    foreach ($c in @(@('temp', 'Air temperature'), @('hum', 'Humidity'), @('dew', 'Dew point'), @('pres', 'Pressure at the site'), @('cloud', $live.cloudname), @('diff', 'Clear-sky difference'), @('sky', 'Sky quality'), @('bortle', 'Bortle (estimate)'))) {
        & $add ('<div><span id="n_{1}">{0}</span><b id="{1}">{2}</b></div>' -f $c[1], $c[0], (& $h $live[$c[0]]))
    }
    & $add ('</div><p class="dim">Bortle is worked out from the sky quality right now, so moonlight and clouds change it. A dash means no value, for example Bortle in daylight or twilight.<span id="nogps"{0}> The sensor has no GPS position yet, so in twilight Bortle can read too high.</span></p></div>' -f $(if ($live.position) { ' hidden' }))

    if ($GpsPort) {
        $how = '<p class="dim">In NINA''s options set the GNSS source to <b>GPSD</b>, host <b>127.0.0.1</b>, port <b>{0}</b>. Then its GPS button (next to the latitude and longitude of your site) fills in this position. Check first that North/South and East/West are right here.</p>' -f $GpsPort
        if ($script:GpsProblem) { $how = '<p id="gpsproblem"><b>{0}</b></p>' -f (& $h $script:GpsProblem) }
        & $add ('<div class="card"><h2>GPS position for NINA</h2><p id="gps">{0}</p>{1}</div>' -f (& $h $live.gps), $how)
    }

    & $add ('<form method="post" action="/setup/save" autocomplete="off"><input type="hidden" name="token" value="{0}"><input type="hidden" name="shown" value="{1}">' -f $SetupToken, $u)
    $was = Get-FormValue
    foreach ($k in $was.Keys) {
        $x = if ($Form -and $Form.ContainsKey('was_' + $k)) { $Form['was_' + $k] } else { $was[$k] }
        & $add ('<input type="hidden" name="was_{0}" value="{1}">' -f $k, (& $h $x))
    }
    & $add '<button type="submit" name="do" value="save" hidden></button>'
    & $add ('<div class="card"><h2>Units</h2><div class="row"><span>Show readings in</span><div><label class="pick"><input type="radio" name="units" value="Metric"{0}> Metric (&deg;C, hPa, m)</label><label class="pick"><input type="radio" name="units" value="Imperial"{1}> Imperial (&deg;F, inHg, ft)</label><p class="dim">For this page, the charts, the readings files and NINA''s Switch tab. NINA reads the gauge names only when it connects, so disconnect and connect the Switch after a change. NINA''s Weather tab is always metric.</p>{2}</div></div></div>' -f $(if ($units -eq 'Metric') { ' checked' }), $(if ($units -eq 'Imperial') { ' checked' }), $(if ($script:GaugeUnits -ne $s.Units) { '<p id="pending"><b>The Switch still has {0} units. Disconnect it in NINA and connect it again.</b></p>' -f $script:GaugeUnits.ToLowerInvariant() }))

    $have = Get-SensorNumber
    $ready = $have.Count -eq $SensorSettings.Count
    $orig = @{}
    $origProblem = ''
    try { $orig = Get-OriginalNumber } catch { $origProblem = $_.Exception.Message }
    $field = {
        param($id, $unit)
        if (-not $ready) { return '<span class="dim">Connect the sensor to see and change this.</span>' }
        $x = '<input type="number" step="any" id="f_{0}" name="{0}" value="{1}"> {2}<input type="hidden" name="was_{0}" value="{3}">' -f $id, $(if ($Form -and $Form.ContainsKey($id)) { & $h $Form[$id] } else { ConvertFrom-SensorNumber $id $have[$id] $u }), $unit, $(if ($Form -and $Form['was_' + $id]) { & $h $Form['was_' + $id] } else { $have[$id] })
        if ($orig.ContainsKey($id) -and $orig[$id] -ne $have[$id]) { $x += ' <span class="dim">(was {0} originally)</span>' -f (ConvertFrom-SensorNumber $id $orig[$id] $u) }
        return $x
    }
    & $add ('<div class="card"><h2>Clouds</h2><div class="row"><label for="f_clear">Clear-sky level</label><div>{0} <button type="button" id="useclear"{1}>Sky is clear right now</button><p class="dim" id="clearnote"></p><p class="dim">The clear-sky difference (how much colder than the air the sky is, as corrected by the sensor) that counts as 0 % clouds. If a clear night still shows clouds, click the button while the sky is clear, then Save.</p></div></div>' -f (& $field 'clear' $deg), $(if (-not $ready) { ' disabled' }))
    & $add ('<div class="row"><label for="f_avg">Average the cloud cover over</label><div><input type="number" id="f_avg" name="avg" min="0" max="120" value="{0}"> minutes<p class="dim">Keeps one passing cloud from making the number jump. 0 = off.</p></div></div></div>' -f (& $val 'avg' $s.CloudAverageMinutes))
    & $add ('<div class="card"><h2>Corrections</h2><p class="dim">The sensor adds these to what it measures. Use them to match an instrument you trust, or to allow for a cover over the sensor.</p><div class="row"><label for="f_temp">Temperature</label><div>{0}</div></div><div class="row"><label for="f_hum">Humidity</label><div>{1}</div></div><div class="row"><label for="f_sky">Sky quality</label><div>{2}</div></div>' -f (& $field 'temp' $deg), (& $field 'hum' '%'), (& $field 'sky' 'mag/arcsec&sup2;'))
    & $add ('<p class="dim">The clear-sky level and these corrections are kept in the sensor itself. The values it had before the first change are remembered.</p><button type="submit" name="do" value="original"{0} data-ask="Put the clear-sky level and the corrections back to what the sensor had before you changed them here?">Restore the sensor''s original values</button>{1}</div>' -f $(if (-not $ready -or -not $orig.Count) { ' disabled' }), $(if ($origProblem) { '<p class="dim">' + (& $h $origProblem) + '</p>' }))

    # Asking Windows takes a while and NINA's requests wait, so not at every look at the page.
    if ($null -eq $script:PortsSeen -or (Get-Now) - $script:PortsSeenAt -gt 30) { $script:PortsSeen = @(Get-UranusComPort); $script:PortsSeenAt = Get-Now }
    $ports = $script:PortsSeen
    $list = @($ports)
    if ($com -and $com -notin $list) { $list += $com }
    $opts = '<option value="">Automatic (recommended)</option>'
    foreach ($p in $list) { $opts += '<option value="{0}"{1}>{0}{2}</option>' -f (& $h $p), $(if ($p -eq $com) { ' selected' }), $(if ($p -notin $ports) { ' (not plugged in)' }) }
    & $add ('<div class="card"><h2>Reading the sensor</h2><div class="row"><label for="f_poll">Read the sensor every</label><div><input type="number" id="f_poll" name="poll" min="1" max="3600" value="{0}"> seconds</div></div><div class="row"><label for="f_skymin">Measure sky quality every</label><div><input type="number" id="f_skymin" name="skymin" min="0" max="1440" value="{1}"> minutes<p class="dim">0 = never; sky quality and Bortle then stay empty. The sensor''s display goes dark while it measures.</p></div></div><div class="row"><label for="f_com">COM port</label><div><select id="f_com" name="com">{2}</select><p class="dim">Automatic finds the Uranus on any port. Pick one only if you have two.</p></div></div>' -f (& $val 'poll' $s.PollSeconds), (& $val 'skymin' $s.SkyQualityMinutes), $opts)
    & $add ('<div class="row"><span>Save the readings</span><div><label><input type="checkbox" name="csv"{0}> Save a line about every minute</label><p class="dim">The <a href="/setup/charts" style="color:var(--link)">Charts</a> page draws them; without this it gets nothing new. One file per night, opens in Excel. Folder: {1}</p></div></div></div>' -f $(if ($csv) { ' checked' }), (& $h $CsvFolder))
    & $add '<p><button class="main" type="submit" name="do" value="save">Save</button> &nbsp; <button type="submit" name="do" value="defaults" data-ask="Set the units, averaging, intervals, COM port and readings file back to their defaults? The settings kept in the sensor stay as they are.">Restore defaults</button></p></form>'

    & $add '<details class="card"><summary>All readings, as NINA gets them</summary><table>'
    foreach ($name in $OcSensors.Keys) {
        $r = Get-ReadingResult (Get-OcKey $name)
        & $add ('<tr><td>Weather</td><td>{0}</td><td>{1}</td></tr>' -f (& $h $name), (& $h $(if ($r.Ok) { $r.Value.ToString($Inv) } else { $r.Message })))
    }
    foreach ($g in $script:Gauges) {
        $r = Get-GaugeResult $g
        & $add ('<tr><td>Gauge</td><td>{0}</td><td>{1}</td></tr>' -f (& $h $g.Name), (& $h $(if ($r.Ok) { $r.Value.ToString($Inv) } else { $r.Message })))
    }
    & $add ('</table></details><p class="dim">Driver {0}</p>' -f $DriverVersion)
    & $add ('<script>var U="{0}",live={1};' -f $u, ((ConvertTo-Json -InputObject $live -Compress).Replace('<', '\u003c')))
    & $add @'
function el(i){return document.getElementById(i)}
function show(){["status","temp","hum","dew","pres","cloud","diff","sky","bortle"].forEach(function(k){el(k).textContent=live[k]});el("n_cloud").textContent=live.cloudname;if(el("gps"))el("gps").textContent=live.gps;el("nogps").hidden=live.position;el("dot").className="dot"+(live.answering?" on":"")}
function tick(){fetch("/setup/live?units="+U,{cache:"no-store"}).then(function(r){return r.json()}).then(function(j){live=j;show()}).catch(function(){live.answering=false;live.status="The driver is not answering.";show()})}
setInterval(tick,5000);
el("useclear").onclick=function(){if(live.clearnow!=="")el("f_clear").value=live.clearnow;el("clearnote").textContent=live.clearnote};
document.querySelectorAll("button[data-ask]").forEach(function(b){b.onclick=function(){return confirm(b.getAttribute("data-ask"))}});
</script></body></html>
'@
    return (New-HttpResult 200 'text/html; charset=utf-8' $b.ToString())
}

# ---------------------------------------------------------------- charts page

$MaxNightBytes = 4MB   # a night is about 0.15 MB: something this big isn't a readings file any more

function Test-Night {
    # A real date as in the file names? The page can't show "2026-13-45".
    param([string]$Text)
    $d = [DateTime]::MinValue
    return [DateTime]::TryParseExact($Text, 'yyyy-MM-dd', $Inv, [System.Globalization.DateTimeStyles]::None, [ref]$d)
}

function Get-NightList {
    # The nights with readings, newest first
    $found = @{}
    if (Test-Path -LiteralPath $CsvFolder) {
        foreach ($f in [System.IO.Directory]::GetFiles($CsvFolder, 'Uranus-*.csv')) {
            $name = [System.IO.Path]::GetFileName($f)
            if ($name -match '^Uranus-(\d{4}-\d\d-\d\d)(-imperial)?(-more)?\.csv\z' -and (Test-Night $Matches[1])) { $found[$name.Substring(7, 10)] = 1 }
        }
    }
    foreach ($r in $script:CsvRows) { if ($r.File -match 'Uranus-(\d{4}-\d\d-\d\d)[^\\]*\z') { $found[$Matches[1]] = 1 } }
    return @($found.Keys | Sort-Object -Descending)
}

function Get-NightText {
    # Everything saved for a night, one file after the other, each with its own heading line: both units
    # if they were changed that night, and lines still waiting to be written. -> @{ Text; Problem }
    param([string]$Night)
    $b = New-Object System.Text.StringBuilder
    $problem = ''
    foreach ($tail in '', '-more', '-imperial', '-imperial-more') {
        $file = Join-Path $CsvFolder ('Uranus-{0}{1}.csv' -f $Night, $tail)
        if (Test-Path -LiteralPath $file) {
            try {
                $fs = New-Object System.IO.FileStream $file, 'Open', 'Read', 'ReadWrite, Delete'   # Excel may have it open
                try {
                    if ($fs.Length -gt $MaxNightBytes) { throw 'it is too big' }
                    [void]$b.Append((New-Object System.IO.StreamReader $fs).ReadToEnd()).Append("`n")
                }
                finally { $fs.Dispose() }
            }
            catch { $problem = 'The file {0} could not be read: {1}' -f (Split-Path -Leaf $file), $_.Exception.Message }
        }
        $waiting = @($script:CsvRows | Where-Object { $_.File -eq $file })
        if ($waiting.Count) { [void]$b.Append($waiting[0].Head).Append("`n").Append((@($waiting | ForEach-Object { $_.Row }) -join "`n")).Append("`n") }
    }
    return @{ Text = $b.ToString(); Problem = $problem }
}

function Get-ChartData {
    # What the charts page asks for. The page reads the lines itself, so a night costs the driver little.
    # Without a night: the present one, or the newest there is while it has no readings.
    param([string]$Night)
    $now = Get-Date
    $current = $now.AddHours(-12).ToString('yyyy-MM-dd', $Inv)
    $nights = @()
    $problem = ''
    try { $nights = @(Get-NightList) } catch { $problem = 'The folder with the readings could not be read: ' + $_.Exception.Message }
    $latest = $current
    if ($current -notin $nights) {
        # Not one from the future (the PC's clock was wrong once) if there is another.
        foreach ($n in @($nights | Where-Object { $_ -lt $current }) + $nights) { $latest = $n; break }
    }
    if (-not (Test-Night $Night)) { $Night = $latest }
    $t = Get-NightText $Night
    if ($t.Problem) { $problem = $t.Problem }
    return [ordered]@{
        night = $Night; current = $current; latest = $latest; nights = $nights; now = $now.ToString('yyyy-MM-dd HH:mm:ss', $Inv)
        units = $script:Settings.Units; saving = [bool]$script:Settings.SaveReadings; problem = $problem
        steps = $BortleSteps; daylight = $DarkestDaylight; text = $t.Text
    }
}

$ChartsPage = @'
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Uranus charts</title><style>
:root{color-scheme:light dark;--bg:#f4f5f7;--card:#fff;--fg:#1c2430;--dim:#5a6575;--line:#d5dae1;--grid:#e7e9ed;--go:#1f5fbf;--s1:#257de0;--s2:#f47230;--bad:#b3261e}
@media(prefers-color-scheme:dark){:root{--bg:#14181f;--card:#1d232d;--fg:#e4e8ee;--dim:#9aa5b4;--line:#4a5566;--grid:#2c3440;--go:#7fb0f5;--s1:#338ced;--s2:#e76624;--bad:#ff8a80}}
body{font:15px/1.45 "Segoe UI",Arial,sans-serif;background:var(--bg);color:var(--fg);margin:0 auto;padding:20px;max-width:1100px}
h1{font-size:22px;margin:0}h2{font-size:16px;margin:0}p{margin:4px 0}a{color:var(--go)}.dim{color:var(--dim);font-size:13px}
.top{display:flex;justify-content:space-between;align-items:baseline;gap:16px}.pick{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:12px 0}
select,button{font:inherit;padding:4px 10px}button{border:1px solid var(--line);border-radius:6px;background:var(--card);color:var(--fg);cursor:pointer}button:disabled{opacity:.45;cursor:default}
.card{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:12px 16px 8px;margin:12px 0}
.head{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:baseline;gap:2px 16px}.head b{font-size:18px;font-weight:600}
.key{display:inline-block;width:16px;height:0;border-top:3px solid;border-radius:2px;vertical-align:middle;margin-right:6px}.leg span{margin-right:16px}
#msg{border-left:4px solid var(--bad)}[hidden]{display:none!important}
svg{display:block;width:100%;height:190px;touch-action:pan-y;outline-offset:2px}svg text{font-size:12px;fill:var(--dim);font-variant-numeric:tabular-nums}
#tip{position:fixed;z-index:9;pointer-events:none;background:var(--card);border:1px solid var(--line);border-radius:6px;padding:8px 12px;box-shadow:0 3px 14px rgba(0,0,0,.25);font-size:13px;white-space:nowrap}
#tip table{border-collapse:collapse}#tip td{padding:1px 0}#tip td:nth-child(2){font-weight:600;padding-right:12px}#tip td:nth-child(3){color:var(--dim)}
.scroll{max-height:420px;overflow:auto;margin:8px 0}.scroll table{border-collapse:collapse;font-size:13px;font-variant-numeric:tabular-nums}
.scroll th,.scroll td{padding:3px 14px 3px 0;text-align:right;white-space:nowrap}.scroll th{position:sticky;top:0;background:var(--card);font-weight:600}
</style></head><body>
<div class="top"><h1>Uranus charts</h1><a href="/setup">Settings</a></div>
<div class="pick"><button type="button" id="prev">&#9664; Earlier night</button><select id="night" aria-label="Night"></select><button type="button" id="next">Later night &#9654;</button><span class="dim" id="state"></span></div>
<div class="card" id="msg" role="status" hidden></div>
<div id="charts"></div>
<details class="card" id="tab"><summary>Show as a table</summary><div class="scroll" id="scroll"></div></details>
<p class="dim">A night runs from noon to noon. A gap in a line means there were no readings, for example with the PC off or the sensor unplugged.</p>
<div id="tip" hidden></div>
<script>
"use strict";
var D=null,rows=[],bad=0,follow=true,picked="",asked=0,last="",at=null,byKey=false,alive=true,fresh=false,plots=[];
function el(i){return document.getElementById(i)}
function make(tag,cls,text){var e=document.createElement(tag);if(cls)e.className=cls;if(text!==undefined)e.textContent=text;return e}
function svg(tag,a,text){var e=document.createElementNS("http://www.w3.org/2000/svg",tag);for(var k in a)e.setAttribute(k,a[k]);if(text!==undefined)e.textContent=text;return e}
var MIN=60000,HOUR=3600000,DEG="\u00b0";
// Times are the PC's own clock, kept as if they were UTC so that no time zone or clock change moves them.
var clock=new Intl.DateTimeFormat(undefined,{hour:"numeric",minute:"2-digit",timeZone:"UTC"}),hourOnly=new Intl.DateTimeFormat(undefined,{hour:"numeric",timeZone:"UTC"}),day=new Intl.DateTimeFormat(undefined,{weekday:"short",month:"short",day:"numeric",year:"numeric",timeZone:"UTC"});
function nightName(n){return "Night of "+day.format(Date.parse(n+"T12:00:00Z"))}
var COLS={temp:"Air temperature",dew:"Dew point",hum:"Humidity",pres:"Pressure at the site",cloud:"Cloud cover now",avg:"Cloud cover average",sky:"Sky quality",bortle:"Bortle"};
function units(){var f=D.units==="Imperial";return{f:f,deg:" "+DEG+(f?"F":"C"),pres:f?" inHg":" hPa"}}
function show(k,v){
  if(v===null||v===undefined)return "-";
  var u=units();
  if(k==="temp"||k==="dew")return v.toFixed(1)+u.deg;
  if(k==="pres")return v.toFixed(u.f?2:1)+u.pres;
  if(k==="sky")return v.toFixed(2);
  if(k==="bortle")return v===8?"8 or 9":String(v);
  return String(Math.round(v*10)/10)+" %";
}
function when(s,noon){
  // "2026-12-21 22:05:00", or what Excel makes of it when it saves the file: "12/21/2026 22:05"
  var m=/^(\d{4})-(\d\d?)-(\d\d?) (\d\d?):(\d\d)(?::(\d\d))?$/.exec(s),tries=[],i,t;
  if(m)tries=[[m[1],m[2],m[3]]];
  else{m=/^(\d\d?)\/(\d\d?)\/(\d{4}) (\d\d?):(\d\d)(?::(\d\d))?$/.exec(s);if(m)tries=[[m[3],m[1],m[2]],[m[3],m[2],m[1]]]}
  for(i=0;i<tries.length;i++){t=Date.UTC(+tries[i][0],tries[i][1]-1,+tries[i][2],+m[4],+m[5],+(m[6]||0));if(t>=noon&&t<noon+24*HOUR)return t}
  return null;
}
function read(text,night){
  // The readings files, one after the other. Each starts with a heading line that also tells its units.
  var noon=Date.parse(night+"T12:00:00Z"),seen={},cols=null,count=0,part=[],f=units().f;
  bad=0;
  function keep(){
    // The clock was set back within a file: what was read later counts, or two readings would share a time.
    // Many steps back are something else, such as a file sorted another way.
    var backs=part.filter(function(r,i){return i&&r.t<part[i-1].t}).length,out=[];
    part.forEach(function(r){if(backs<=3)while(out.length&&out[out.length-1].t>=r.t)out.pop();out.push(r)});
    out.forEach(function(r){seen[r.t]=r});
    part=[];
  }
  text.split(/\r\n|\n|\r/).forEach(function(line){
    var c=line.replace(/^\ufeff/,"").split(",").map(function(x){return x.trim().replace(/^"(.*)"$/,"$1")});
    if(!c.join(""))return;
    if(c[0]==="Time"){
      keep();cols=[];count=c.length;
      c.forEach(function(h,i){for(var k in COLS)if(h.indexOf(COLS[k])===0)cols.push([k,i,h.indexOf("(deg F)")>0||h.indexOf("(inHg)")>0])});
      return;
    }
    var t=cols?when(c[0],noon):null;
    // Excel may leave out empty fields at the end; the driver never does.
    if(t===null||c.length>count||(c.length<count&&c[0].indexOf("/")<0)){bad++;return}
    var r={t:t},broken=false;
    cols.forEach(function(x){
      var k=x[0],s=c[x[1]],v=Number(s);
      if(s===undefined||s===""){r[k]=null;return}
      if(!isFinite(v)){broken=true;return}
      if(x[2]!==f){
        if(k==="temp"||k==="dew")v=f?v*1.8+32:(v-32)/1.8;
        if(k==="pres")v=f?v/33.8638866667:v*33.8638866667;
      }
      r[k]=v;
    });
    if(broken)bad++;else part.push(r);
  });
  keep();
  return Object.keys(seen).map(Number).sort(function(a,b){return a-b}).map(function(t){return seen[t]});
}
function nice(span,n){var p=Math.pow(10,Math.floor(Math.log10(span/n))),x=span/n/p;return(x<=1?1:x<=2?2:x<=2.5?2.5:x<=5?5:10)*p}
function extreme(k,high){var b=null;rows.forEach(function(r){if(r[k]!==null&&r[k]!==undefined&&(b===null||(high?r[k]>b[k]:r[k]<b[k])))b=r});return b}
function lowHigh(k){var a=extreme(k,false),b=extreme(k,true);return a?"Lowest "+show(k,a[k])+" at "+clock.format(a.t)+", highest "+show(k,b[k])+" at "+clock.format(b.t):""}
var CHARTS=[
  {title:"Cloud cover",lines:[["cloud","Cloud cover",1],["avg","Average",2]],full:[0,100],
   note:function(){var a=extreme("cloud",false),b=extreme("cloud",true);return a?"0 % is clear. This night between "+show("cloud",a.cloud)+" and "+show("cloud",b.cloud):""}},
  {title:"Sky quality and Bortle",lines:[["sky","Sky quality",1]],least:1,bortle:true,
   note:function(){var b=extreme("sky",true);return b?"Higher is darker (mag/arcsec\u00b2). Darkest "+show("sky",b.sky)+" at "+clock.format(b.t)+(b.bortle!==null&&b.bortle!==undefined?", Bortle "+show("bortle",b.bortle):""):""}},
  {title:"Temperature and dew point",lines:[["temp","Air temperature",2],["dew","Dew point",1]],least:5,
   note:function(){var b=null;rows.forEach(function(r){if(r.temp!==null&&r.dew!==null&&r.temp!==undefined&&r.dew!==undefined&&(!b||r.temp-r.dew<b.temp-b.dew))b=r});
     return b?"Dew forms when the lines meet. Closest "+(b.temp-b.dew).toFixed(1)+units().deg+" apart at "+clock.format(b.t):""}},
  {title:"Humidity",lines:[["hum","Humidity",1]],full:[0,100],note:function(){return lowHigh("hum")}},
  {title:"Pressure at the site",lines:[["pres","Pressure",1]],least:4,leastF:0.12,note:function(){return lowHigh("pres")}}
];
var L=56,R=84,T=10,B=26,H=190;
function has(k){return rows.some(function(r){return r[k]!==null&&r[k]!==undefined})}
function draw(){
  var box=el("charts"),focus=plots.map(function(p){return p.svg}).indexOf(document.activeElement);
  plots=[];
  fresh=isFresh();   // "Now" or "Last"
  var frag=document.createDocumentFragment();
  if(rows.length)CHARTS.forEach(function(c){frag.appendChild(card(c))});
  box.replaceChildren(frag);
  plots.forEach(plot);
  if(focus>=0&&plots[focus])plots[focus].svg.focus({preventScroll:true});
  mark();
}
function isFresh(){return alive&&rows.length>0&&D.night===D.current&&Date.parse(D.now.replace(" ","T")+"Z")-rows[rows.length-1].t<5*MIN}
function card(c){
  var d=make("div","card"),h=make("div","head"),lines=c.lines.filter(function(l){return has(l[0])}),end=rows[rows.length-1];
  h.appendChild(make("h2","",c.title));
  var v=lines.map(function(l){return show(l[0],end[l[0]])}).filter(function(x){return x!=="-"});
  if(c.bortle&&v.length&&end.bortle)v.push("Bortle "+show("bortle",end.bortle));
  if(v.length){var n=make("div");n.appendChild(make("span","dim",(fresh?"Now ":"Last ")+"\u00a0"));n.appendChild(make("b","",v.join(" / ")));h.appendChild(n)}
  d.appendChild(h);
  d.appendChild(make("p","dim",c.note()));
  if(lines.length>1){
    var g=make("div","dim leg");
    lines.forEach(function(l){var s=make("span"),k=make("i","key");k.style.borderColor="var(--s"+l[2]+")";s.appendChild(k);s.appendChild(document.createTextNode(l[1]));g.appendChild(s)});
    d.appendChild(g);
  }
  if(!lines.length){d.appendChild(make("p","dim","No values this night."));return d}
  var s=svg("svg",{role:"img",tabindex:"0","aria-label":c.title+". "+c.note()+". Arrow keys move through the readings."});
  d.appendChild(s);
  plots.push({c:c,lines:lines,svg:s});
  return d;
}
function scaleY(p){
  var c=p.c,lo=Infinity,hi=-Infinity;
  p.lines.forEach(function(l){rows.forEach(function(r){var v=r[l[0]];if(v!==null&&v!==undefined){lo=Math.min(lo,v);hi=Math.max(hi,v)}})});
  if(c.full){lo=Math.min(lo,c.full[0]);hi=Math.max(hi,c.full[1]);return{lo:lo,hi:hi,step:25}}
  if(c.bortle&&hi>D.daylight+1){lo=Math.max(lo,hi-3.5);hi+=0.3}   // else daylight would squash the night; room for the Bortle name above
  var least=units().f&&c.leastF?c.leastF:c.least;
  if(hi-lo<least){var m=(hi+lo)/2;lo=m-least/2;hi=m+least/2}
  var st=nice(hi-lo,c.bortle?5:4);
  return{lo:Math.floor(lo/st+1e-9)*st,hi:Math.ceil(hi/st-1e-9)*st,step:st};
}
function plot(p,n){
  var s=p.svg,W=Math.max(320,s.clientWidth),y=scaleY(p),x0=rows[0].t,x1=Math.max(rows[rows.length-1].t,x0+10*MIN),i,t,v;
  s.setAttribute("viewBox","0 0 "+W+" "+H);
  p.x=function(t){return L+(t-x0)/(x1-x0)*(W-L-R)};
  p.y=function(v){return H-B-(v-y.lo)/(y.hi-y.lo)*(H-B-T)};
  p.time=function(px){return x0+(px*W/s.clientWidth-L)/(W-L-R)*(x1-x0)};
  var dec=Math.max(0,Math.ceil(-Math.log10(y.step)-1e-9));if(Math.abs(y.step*Math.pow(10,dec)-Math.round(y.step*Math.pow(10,dec)))>1e-6)dec++;
  for(i=0;(v=y.lo+i*y.step)<=y.hi+y.step/1000;i++){
    s.appendChild(svg("line",{x1:L,x2:W-R,y1:p.y(v),y2:p.y(v),stroke:i?"var(--grid)":"var(--line)"}));
    s.appendChild(svg("text",{x:L-8,y:p.y(v)+4,"text-anchor":"end"},v.toFixed(dec)));
  }
  var gap=[5,10,15,30,60,120,180,240,360].filter(function(g){return(x1-x0)/(g*MIN)<=(W-L-R)/76})[0]||720;
  for(t=Math.ceil(x0/(gap*MIN))*gap*MIN;t<=x1;t+=gap*MIN){
    s.appendChild(svg("line",{x1:p.x(t),x2:p.x(t),y1:H-B,y2:H-B+4,stroke:"var(--line)"}));
    s.appendChild(svg("text",{x:p.x(t),y:H-7,"text-anchor":"middle"},(gap>=60?hourOnly:clock).format(t)));
  }
  if(p.c.bortle){
    // What the scale on the left means as Bortle: the same limits the driver uses.
    var top=y.hi;
    D.steps.concat([[D.daylight,8]]).forEach(function(b){
      var lo=Math.max(b[0],y.lo),hi=Math.min(top,y.hi);top=b[0];
      if(hi<=lo)return;
      if(b[0]>y.lo)s.appendChild(svg("line",{x1:W-R,x2:W-R+6,y1:p.y(b[0]),y2:p.y(b[0]),stroke:"var(--dim)"}));
      if(p.y(lo)-p.y(hi)>=12)s.appendChild(svg("text",{x:W-R+10,y:(p.y(lo)+p.y(hi))/2+4},"Bortle "+(b[1]===8?"8-9":b[1])));
    });
  }
  s.appendChild(svg("clipPath",{id:"clip"+n})).appendChild(svg("rect",{x:L-4,y:T-4,width:W-L-R+8,height:H-B-T+6}));
  // A gap: much longer than between the readings around it. Not the whole night: the interval can be changed.
  var steps=rows.map(function(r,i){return i?r.t-rows[i-1].t:0}),gaps=steps.map(function(x,i){
    if(x<=3*MIN)return false;
    var a=steps.slice(Math.max(1,i-3),i+4).sort(function(a,b){return a-b});
    return x>2.5*a[Math.floor(a.length/2)];
  });
  p.lines.forEach(function(l){
    var d="",before=false;
    rows.forEach(function(r,i){
      var v=r[l[0]];
      if(v===null||v===undefined){before=false;return}
      var q=p.x(r.t).toFixed(1)+" "+p.y(v).toFixed(1);
      d+=before&&!gaps[i]?"L"+q:"M"+q+"h0";
      before=true;
    });
    s.appendChild(svg("path",{d:d,fill:"none",stroke:"var(--s"+l[2]+")","stroke-width":2,"stroke-linejoin":"round","stroke-linecap":"round","clip-path":"url(#clip"+n+")","data-line":l[0]}));
  });
  p.cross=s.appendChild(svg("g",{}));
  s.onpointermove=s.onpointerdown=function(e){at=nearest(p.time(e.clientX-s.getBoundingClientRect().left)).t;byKey=false;mark();tip(e.clientX,e.clientY)};
  s.onpointerleave=function(){at=null;mark()};
  s.onblur=function(){if(byKey){at=null;mark()}};
  s.onkeydown=function(e){
    var move={ArrowLeft:-1,ArrowRight:1,PageUp:-30,PageDown:30,Home:-1e9,End:1e9}[e.key];
    if(e.key==="Escape"){at=null;mark();return}
    if(!move)return;
    e.preventDefault();byKey=true;
    var i=at===null?(move<0?rows.length:-1):rows.indexOf(nearest(at));
    at=rows[Math.max(0,Math.min(rows.length-1,i+move))].t;mark();
    var b=s.getBoundingClientRect();tip(b.left+p.x(at)*s.clientWidth/W,b.top+40);
  };
}
function nearest(t){
  var a=0,b=rows.length-1;
  while(b-a>1){var m=(a+b)>>1;if(rows[m].t<=t)a=m;else b=m}
  return Math.abs(rows[a].t-t)<=Math.abs(rows[b].t-t)?rows[a]:rows[b];
}
function mark(){
  // The same moment on every chart
  var r=at===null||!rows.length?null:nearest(at);
  if(!r)el("tip").hidden=true;
  plots.forEach(function(p){
    p.cross.replaceChildren();
    if(!r)return;
    p.cross.appendChild(svg("line",{x1:p.x(r.t),x2:p.x(r.t),y1:T,y2:H-B,stroke:"var(--dim)"}));
    p.lines.forEach(function(l){var v=r[l[0]];if(v!==null&&v!==undefined&&p.y(v)<=H-B+1)p.cross.appendChild(svg("circle",{cx:p.x(r.t),cy:p.y(v),r:4.5,fill:"var(--s"+l[2]+")",stroke:"var(--card)","stroke-width":2}))});
  });
}
function tip(px,py){
  var r=nearest(at),b=el("tip"),t=make("table");
  b.replaceChildren(make("div","",clock.format(r.t)),t);
  [["cloud",1],["avg",2],["sky",1],["bortle",0],["temp",2],["dew",1],["hum",1],["pres",1]].forEach(function(x){
    if(!has(x[0]))return;
    var tr=make("tr"),k=make("td");
    if(x[1]){var i=make("i","key");i.style.borderColor="var(--s"+x[1]+")";k.appendChild(i)}
    tr.appendChild(k);tr.appendChild(make("td","",show(x[0],r[x[0]])));tr.appendChild(make("td","",COLS[x[0]].replace(" now","")));t.appendChild(tr);
  });
  b.hidden=false;
  var w=b.offsetWidth,h=b.offsetHeight;
  b.style.left=Math.max(4,px+18+w>innerWidth?px-18-w:px+18)+"px";
  b.style.top=Math.max(4,Math.min(innerHeight-h-4,py-h/2))+"px";
}
function table(){
  if(!el("tab").open)return;
  var t=make("table"),h=make("tr"),keys=Object.keys(COLS).filter(has),b=make("tbody");
  h.appendChild(make("th","","Time"));keys.forEach(function(k){h.appendChild(make("th","",COLS[k]))});
  var th=make("thead");th.appendChild(h);t.appendChild(th);
  rows.forEach(function(r){var tr=make("tr");tr.appendChild(make("td","",clock.format(r.t)));keys.forEach(function(k){tr.appendChild(make("td","",show(k,r[k])))});b.appendChild(tr)});
  t.appendChild(b);
  var s=el("scroll"),y=s.scrollTop;s.replaceChildren(t);s.scrollTop=y;
}
function message(){
  var m=[];
  if(D.problem)m.push(D.problem);
  if(!D.saving)m.push("Saving the readings is turned off, so nothing new is added here. Turn it on under Settings.");
  if(bad)m.push(bad===1?"One line in the readings file could not be understood and is left out.":bad+" lines in the readings file could not be understood and are left out.");
  if(!rows.length)m.push(D.saving&&D.night===D.current?"No readings yet. The first one is added within about a minute of the sensor answering.":"No readings for this night.");
  el("msg").replaceChildren.apply(el("msg"),m.map(function(x){return make("p","",x)}));
  el("msg").hidden=!m.length;
}
function picker(){
  var s=el("night"),list=D.nights.slice();
  if(list.indexOf(D.night)<0){list.push(D.night);list.sort().reverse()}
  var key=list.join()+D.current;
  if(s.dataset.key!==key){s.replaceChildren.apply(s,list.map(function(n){var o=make("option","",nightName(n)+(n===D.current?" (now)":""));o.value=n;return o}));s.dataset.key=key}
  choose(D.night);
}
function choose(n){var s=el("night");s.value=n;el("prev").disabled=s.selectedIndex>=s.options.length-1;el("next").disabled=s.selectedIndex<=0}
function load(){
  // A slow answer to an earlier question must not replace a newer one.
  var mine=++asked;
  return fetch("/setup/charts/data"+(follow?"":"?night="+picked),{cache:"no-store"}).then(function(r){if(!r.ok)throw 0;return r.json()}).then(function(j){
    if(mine!==asked)return;
    D=j;alive=true;
    picked=D.night;follow=D.night===D.latest;   // the newest night: go on with the next one when it starts
    el("state").textContent=D.night===D.current&&D.saving?"Updates by itself":"";
    picker();
    // Drawn again only if there is something new
    var key=D.night+D.current+D.units+D.saving+D.problem+D.text;
    if(key===last){if(fresh!==isFresh())draw();return}
    last=key;rows=read(D.text,D.night);
    message();draw();table();
  }).catch(function(e){
    if(mine!==asked)return;
    if(e instanceof RangeError||e instanceof ReferenceError)console.error(e);
    alive=false;el("state").textContent="The driver is not answering. Trying again.";
    if(D){choose(D.night);if(fresh)draw()}   // the list says what the charts show
  });
}
function pick(n){picked=n;follow=false;at=null;choose(n);load()}
el("night").onchange=function(){pick(this.value)};
el("prev").onclick=function(){var s=el("night");pick(s.options[s.selectedIndex+1].value)};
el("next").onclick=function(){var s=el("night");pick(s.options[s.selectedIndex-1].value)};
el("tab").ontoggle=table;
var width=0;
new ResizeObserver(function(){var w=el("charts").clientWidth;if(w!==width){width=w;if(D)draw()}}).observe(el("charts"));
load();
setInterval(function(){if(follow||!alive)load()},30000);
addEventListener("pageshow",function(e){if(e.persisted)load()});   // back from the settings page
</script></body></html>
'@

function Invoke-SetupRequest {
    # Everything under /setup. $null = not one of its addresses.
    param([string]$Verb, [string]$Path, [string]$Query, [string]$Body, [string]$HostName)
    if ($Path -notin '', '/setup', '/setup/v1/observingconditions/0/setup', '/setup/v1/switch/0/setup', '/setup/live', '/setup/save', '/setup/charts', '/setup/charts/data') { return $null }
    # A web site could point its own name at this PC to get at these pages; its name gives it away.
    if ($HostName -and $HostName -notmatch '^(127\.0\.0\.1|localhost)(:\d+)?$') { return (New-HttpResult 403 'text/plain; charset=utf-8' 'Open this page at 127.0.0.1.') }
    if ($Path -eq '/setup/live' -and $Verb -eq 'GET') {
        $to = ConvertTo-Setting 'Units' (ConvertFrom-FormString $Query)['units']
        if (-not $to) { $to = $script:Settings.Units }
        return (New-HttpResult 200 'application/json; charset=utf-8' (ConvertTo-Json -InputObject (Get-LiveValue $to) -Compress))
    }
    if ($Path -eq '/setup/charts' -and $Verb -eq 'GET') { return (New-HttpResult 200 'text/html; charset=utf-8' $ChartsPage) }
    if ($Path -eq '/setup/charts/data' -and $Verb -eq 'GET') {
        return (New-HttpResult 200 'application/json; charset=utf-8' (ConvertTo-Json -InputObject (Get-ChartData (ConvertFrom-FormString $Query)['night']) -Depth 4 -Compress))
    }
    if ($Path -eq '/setup/save') {
        $back = New-HttpResult 303 'text/plain; charset=utf-8' ''
        $back.Location = '/setup'
        if ($Verb -ne 'POST') { return $back }
        $form = ConvertFrom-FormString $Body -ExactCase
        if ($form['token'] -cne $SetupToken) {
            $script:SetupNote = @{ Ok = $false; Lines = @('Nothing was saved: that page was opened before the driver was restarted. Set it again here, then click Save.') }
            return $back
        }
        $r = Save-SetupForm $form
        if ($r.Errors.Count -and -not $r.Saved -and $form['do'] -eq 'save') { return Get-SetupPage $form $r.Errors }
        if ($r.Errors.Count) { $script:SetupNote = @{ Ok = $false; Lines = $r.Errors } } else { $script:SetupNote = @{ Ok = $true; Lines = $r.Notes } }
        return $back
    }
    if ($Verb -eq 'GET') { return Get-SetupPage }
    return New-BadRequest 'Only GET.'
}

function Invoke-AlpacaRequest {
    # One HTTP request -> @{ Status; ContentType; Body }
    param([string]$Verb, [string]$Path, [string]$Query, [string]$Body, [string]$HostName)
    if ($Verb -eq 'PUT') { $params = ConvertFrom-FormString $Body -ExactCase }
    else { $params = ConvertFrom-FormString $Query }
    $p = $Path.TrimEnd('/').ToLowerInvariant()
    if ($Verb -eq 'GET') {
        switch ($p) {
            '/management/apiversions' { return New-AlpacaResult $params @(1) }
            '/management/v1/description' {
                return New-AlpacaResult $params ([ordered]@{ ServerName = 'Uranus Alpaca driver'; Manufacturer = 'Unofficial (not Pegasus Astro)'; ManufacturerVersion = $DriverVersion; Location = $env:COMPUTERNAME })
            }
            '/management/v1/configureddevices' {
                return New-AlpacaResult $params @(
                    [ordered]@{ DeviceName = 'Uranus Meteo'; DeviceType = 'ObservingConditions'; DeviceNumber = 0; UniqueID = $OcUniqueId },
                    [ordered]@{ DeviceName = 'Uranus Meteo gauges'; DeviceType = 'Switch'; DeviceNumber = 0; UniqueID = $SwUniqueId })
            }
        }
    }
    $res = Invoke-SetupRequest $Verb $p $Query $Body $HostName
    if ($null -ne $res) { return $res }
    if ($Path.TrimEnd('/') -match '^/api/v1/([a-z]+)/(-?\w+)/([a-z]+)$') {
        $type = $Matches[1]; $num = $Matches[2]; $method = $Matches[3].ToLowerInvariant()
        if ($type -cnotin 'observingconditions', 'switch' -or $num -ne '0') {
            return New-BadRequest ('No device {0} number {1} here.' -f $type, $num)
        }
        if ($Verb -ne 'GET' -and $Verb -ne 'PUT') { return New-BadRequest 'Only GET and PUT.' }
        $res = Invoke-CommonMethod $type $method $Verb $params
        if ($null -ne $res) { return $res }
        if ($type -eq 'observingconditions') { $res = Invoke-OcMethod $method $Verb $params }
        else { $res = Invoke-SwitchMethod $method $Verb $params }
        if ($null -ne $res) { return $res }
        return New-BadRequest ('Unknown method {0}.' -f $method)
    }
    return (New-HttpResult 404 'text/plain; charset=utf-8' 'Not found.')
}

function Send-HttpResult {
    param($Stream, $Result)
    $reasons = @{ 200 = 'OK'; 303 = 'See Other'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 500 = 'Internal Server Error' }
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Result.Body)
    $head = ('HTTP/1.1 {0} {1}' -f $Result.Status, $reasons[$Result.Status]) + "`r`n" +
    'Content-Type: ' + $Result.ContentType + "`r`n" +
    'Content-Length: ' + $bodyBytes.Length + "`r`n" +
    $(if ($Result.Location) { 'Location: ' + $Result.Location + "`r`n" }) +
    "Cache-Control: no-store`r`nX-Frame-Options: DENY`r`nConnection: close`r`n`r`n"
    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($headBytes, 0, $headBytes.Length)
    $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
    $Stream.Flush()
}

function Read-HttpRequest {
    # The bytes received so far -> $null (not complete yet), @{ Bad = text } or @{ Verb; Path; Query; Body }
    param([byte[]]$Data)
    $text = [System.Text.Encoding]::ASCII.GetString($Data)
    $headerEnd = $text.IndexOf("`r`n`r`n")
    if ($headerEnd -lt 0) { return $null }
    $lines = $text.Substring(0, $headerEnd).Split("`n")
    $requestLine = $lines[0].Trim().Split(' ')
    if ($requestLine.Count -lt 2) { return @{ Bad = 'Bad request line.' } }
    $length = [long]0
    $hostName = ''
    foreach ($l in $lines) {
        if ($l -match '^Host\s*:\s*(\S*)\s*$') { $hostName = $Matches[1] }
        if ($l -match '^\s*Content-Length\s*:\s*(\d{1,15})\s*$') { $length = [long]$Matches[1] }
    }
    if ($length -gt 65536) { return @{ Bad = 'Body too large.' } }
    $bodyStart = $headerEnd + 4
    if (($Data.Length - $bodyStart) -lt $length) { return $null }
    $body = ''
    if ($length -gt 0) { $body = [System.Text.Encoding]::UTF8.GetString($Data, $bodyStart, [int]$length) }
    $target = $requestLine[1]
    $q = $target.IndexOf('?')
    if ($q -ge 0) { $path = $target.Substring(0, $q); $query = $target.Substring($q + 1) } else { $path = $target; $query = '' }
    return @{ Verb = $requestLine[0].ToUpperInvariant(); Path = [System.Uri]::UnescapeDataString($path); Query = $query; Body = $body; HostName = $hostName }
}

$script:Clients = New-Object System.Collections.Generic.List[object]   # connections whose request isn't complete yet
$MaxClients = 50

function Step-HttpClient {
    # Takes what the connection has sent and answers once the request is complete. Never waits, so a
    # program that connects and sends nothing can't hold up the others. $true = done with it.
    param($C)
    try {
        $sock = $C.Client.Client
        $n = $sock.Available
        if ($n -gt 0) {
            $buf = New-Object byte[] $n
            $n = $C.Client.GetStream().Read($buf, 0, $n)
            $C.Data.Write($buf, 0, $n)
            if ($C.Data.Length -gt 200000) { return $true }
            $req = Read-HttpRequest $C.Data.ToArray()
            if ($req) {
                if ($req.Bad) { $result = New-BadRequest $req.Bad }
                else {
                    try { $result = Invoke-AlpacaRequest $req.Verb $req.Path $req.Query $req.Body $req.HostName }
                    catch {
                        Write-Log ('Error answering {0} {1}: {2}' -f $req.Verb, $req.Path, $_.Exception.Message)
                        $result = New-HttpResult 500 'text/plain; charset=utf-8' ('Driver error: ' + $_.Exception.Message)
                    }
                }
                Send-HttpResult $C.Client.GetStream() $result
                return $true
            }
        }
        elseif ($sock.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $sock.Available -eq 0) { return $true }   # it hung up
        return ((Get-Now) - $C.Since -gt 5)
    }
    catch { return $true }
}

function Invoke-HttpClients {
    foreach ($c in $script:Clients.ToArray()) {
        if (Step-HttpClient $c) {
            [void]$script:Clients.Remove($c)
            try { $c.Client.Close() } catch { }
        }
    }
}

function Close-HttpClients {
    foreach ($c in $script:Clients.ToArray()) { try { $c.Client.Close() } catch { } }
    $script:Clients.Clear()
}

# ---------------------------------------------------------------- main loop

$isFirst = $false
$script:OneAtATime = New-Object System.Threading.Mutex($true, $MutexName, [ref]$isFirst)
if (-not $isFirst) {
    Write-Log 'The Uranus Alpaca driver is already running. Nothing to do.'
    exit 0
}
$stopEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, $StopEventName)
$aliveEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, $AliveEventName)

Write-Log ('Started (driver {0}, port {1}, read every {2} s, sky quality every {3} min).' -f $DriverVersion, $Port, $PollSeconds, $SkyQualityMinutes)
$listener = $null
$portNoted = $false
while (-not $listener) {
    $try = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), $Port
    [void]$aliveEvent.Set()
    try {
        if (Test-PortTaken ([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) $Port) { throw 'in use' }
        $try.Start(); $listener = $try
    }
    catch {
        if (-not $portNoted) { Write-Log ('Port {0} is already in use by another program. Trying again every 10 s; or pick another with -Port.' -f $Port); $portNoted = $true }
        if ($stopEvent.WaitOne(10000)) { Write-Log 'Stopped.'; $stopEvent.Dispose(); $script:OneAtATime.ReleaseMutex(); exit 0 }
    }
}
if ($portNoted) { Write-Log ('Port {0} is free now. Carrying on.' -f $Port) }
$DiscoveryRetrySeconds = 60
$script:DiscoveryNoted = $false
function Open-Discovery {
    # -> the discovery socket, or $null if another program holds the port for itself
    $u = $null
    try {
        $u = New-Object System.Net.Sockets.UdpClient
        $u.ExclusiveAddressUse = $false
        $u.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
        # Loopback only: programs on this PC send discovery there (127.255.255.255), and a loopback
        # socket never makes Windows Firewall ask about network access.
        $u.Client.Bind((New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Loopback), $DiscoveryPort))
        if ($script:DiscoveryNoted) { Write-Log 'Alpaca discovery is on now.'; $script:DiscoveryNoted = $false }
        return $u
    }
    catch {
        if (-not $script:DiscoveryNoted) { Write-Log ('Alpaca discovery is off (UDP {0}: {1}). Trying again every minute; until then add the driver by hand: 127.0.0.1 port {2}.' -f $DiscoveryPort, $_.Exception.Message, $Port); $script:DiscoveryNoted = $true }
        if ($u) { $u.Close() }
        return $null
    }
}
$udp = Open-Discovery
$gpsListener = Open-GpsServer
$nextDiscovery = (Get-Now) + $DiscoveryRetrySeconds
$discoveryReply = [System.Text.Encoding]::ASCII.GetBytes('{"AlpacaPort": ' + $Port + '}')

$errorsInARow = 0
$lastError = ''
try {
    while (-not $stopEvent.WaitOne(0)) {
        try {
            [void]$aliveEvent.Set()
            if ((Get-Now) -ge $nextDiscovery) {
                if (-not $udp) { $udp = Open-Discovery }
                if (-not $gpsListener) { $gpsListener = Open-GpsServer }
                $nextDiscovery = (Get-Now) + $DiscoveryRetrySeconds
            }
            # Wait until something arrives, 50 ms at most.
            $ready = New-Object System.Collections.ArrayList
            if ($script:Clients.Count -lt $MaxClients) { [void]$ready.Add($listener.Server) }
            if ($udp) { [void]$ready.Add($udp.Client) }
            foreach ($c in $script:Clients) { [void]$ready.Add($c.Client.Client) }
            if ($gpsListener) { [void]$ready.Add($gpsListener.Server) }
            foreach ($c in $script:GpsClients) { [void]$ready.Add($c.Client.Client) }
            [System.Net.Sockets.Socket]::Select($ready, $null, $null, 50000)

            if ($ready.Contains($listener.Server)) {
                $new = $listener.AcceptTcpClient()
                $new.SendTimeout = 3000
                $script:Clients.Add(@{ Client = $new; Data = (New-Object System.IO.MemoryStream); Since = (Get-Now) })
            }
            Invoke-HttpClients
            if ($gpsListener -and $ready.Contains($gpsListener.Server)) {
                $new = @{ Client = $gpsListener.AcceptTcpClient(); Text = ''; Watch = $false; Since = (Get-Now) }
                $new.Client.SendTimeout = 500
                if ($script:GpsClients.Count -ge $MaxGpsClients) { Remove-GpsClient $script:GpsClients[0] }   # the oldest makes room
                $script:GpsClients.Add($new)
                foreach ($report in @(Get-GpsAnswer $new 'VERSION' '')) { [void](Send-GpsLine $new $report) }   # gpsd says hello
            }
            foreach ($c in $script:GpsClients.ToArray()) { if (Step-GpsClient $c) { Remove-GpsClient $c } }
            if ($udp -and $ready.Contains($udp.Client)) {
                $from = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
                try {
                    $msg = $udp.Receive([ref]$from)
                    $text = [System.Text.Encoding]::ASCII.GetString($msg)
                    # Like ASCOM's own drivers: answer only discovery from this PC.
                    if ([System.Net.IPAddress]::IsLoopback($from.Address) -and $text.ToLowerInvariant().Contains('alpacadiscovery1')) {
                        [void]$udp.Send($discoveryReply, $discoveryReply.Length, $from)
                    }
                }
                catch { }
            }
            if ((Get-Now) -ge $script:NextPoll) { Update-LockedSetting; Invoke-Poll; Send-GpsUpdate }
            $errorsInARow = 0
        }
        catch {
            # Nothing here should fail; if it does, say so and carry on. If it keeps failing, end with
            # exit code 1 so the watcher starts the driver afresh.
            $errorsInARow++
            if ($_.Exception.Message -ne $lastError) { $lastError = $_.Exception.Message; Write-Log ('Unexpected error: {0} (line {1})' -f $lastError, $_.InvocationInfo.ScriptLineNumber) }
            Close-HttpClients
            Close-GpsClients
            if ($errorsInARow -ge 20) { Write-Log 'It keeps failing. Ending the driver.'; exit 1 }
            Start-Sleep -Milliseconds 500
        }
    }
    Write-Log 'Stopped.'
}
finally {
    if ($script:CsvRows.Count) { Write-CsvWaiting -Last }
    Close-Sensor
    Close-HttpClients
    Close-GpsClients
    try { $listener.Stop() } catch { }
    if ($gpsListener) { try { $gpsListener.Stop() } catch { } }
    if ($udp) { $udp.Close() }
    $stopEvent.Dispose()
    $script:OneAtATime.ReleaseMutex()
}
exit 0
