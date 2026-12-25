# 킥 다운로더 (화면 버전) - 킥(Kick) 다시보기/클립을 mp4로 저장합니다.
# '킥다운로더.bat'을 더블클릭하면 이 파일이 창으로 실행됩니다.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root         = $PSScriptRoot
$ToolDir      = Join-Path $Root '도구'
$YtDlp        = Join-Path $ToolDir 'yt-dlp.exe'
$Ffmpeg       = Join-Path $ToolDir 'ffmpeg.exe'
$Ffprobe      = Join-Path $ToolDir 'ffprobe.exe'
$UpdateLog    = Join-Path $ToolDir 'last-update.txt'
$SettingsFile = Join-Path $Root 'settings.json'
$ErrorLogFile = Join-Path $Root 'error-log.txt'

$ListCount = 20   # 최근 다시보기 목록 개수
$SpeedLevels = @(4, 8, 16)   # 다운로드 속도 버튼별 동시 연결 수 (보통/빠름/최대)

# ---------------------------------------------------------------- 설정

$script:Settings = [pscustomobject]@{
    Channel     = 'unikun52'
    SaveDir     = (Join-Path $Root '영상')
    Connections = 8
}

function Read-Settings {
    if (-not (Test-Path -LiteralPath $SettingsFile)) { return }
    try {
        $s = Get-Content -LiteralPath $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($s.Channel) { $script:Settings.Channel = "$($s.Channel)".Trim().ToLower() }
        if ($s.SaveDir) { $script:Settings.SaveDir = "$($s.SaveDir)" }
        if ($s.Connections -and ($SpeedLevels -contains [int]$s.Connections)) { $script:Settings.Connections = [int]$s.Connections }
    }
    catch { }
}

function Save-Settings {
    try { $script:Settings | ConvertTo-Json | Set-Content -LiteralPath $SettingsFile -Encoding UTF8 }
    catch { }
}

# ---------------------------------------------------------------- 도구 설치 (백그라운드에서 실행)

# 공식 GitHub 배포 파일을 받고, 함께 공개된 SHA-256 값과 비교해 검증합니다.
$InstallScript = {
    param([string]$ToolDir)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $ytBase = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download'
    $ffBase = 'https://github.com/yt-dlp/FFmpeg-Builds/releases/latest/download'
    $ffZip  = 'ffmpeg-master-latest-win64-gpl.zip'

    function Get-VerifiedFile([string]$Base, [string]$Name, [string]$SumName, [string]$Target) {
        $temp = "$Target.tmp"
        $sums = "$Target.sums"
        try {
            Invoke-WebRequest -Uri "$Base/$SumName" -OutFile $sums -UseBasicParsing
            Invoke-WebRequest -Uri "$Base/$Name" -OutFile $temp -UseBasicParsing
            $expected = $null
            foreach ($line in (Get-Content -LiteralPath $sums)) {
                $parts = $line.Trim() -split '\s+\*?', 2
                if ($parts.Count -eq 2 -and $parts[1] -eq $Name) { $expected = $parts[0] }
            }
            if (-not $expected) { throw "$Name 의 검증값을 찾지 못했습니다." }
            $actual = (Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
            if ($actual -ne $expected) { throw "$Name 파일이 손상되었습니다. 다시 실행해 주세요." }
            Move-Item -LiteralPath $temp -Destination $Target -Force
        }
        finally {
            foreach ($f in @($temp, $sums)) {
                if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
            }
        }
    }

    try {
        if (-not (Test-Path -LiteralPath $ToolDir)) { [void](New-Item -ItemType Directory -Path $ToolDir) }

        $yt = Join-Path $ToolDir 'yt-dlp.exe'
        if (-not (Test-Path -LiteralPath $yt)) {
            Get-VerifiedFile $ytBase 'yt-dlp.exe' 'SHA2-256SUMS' $yt
            Set-Content -LiteralPath (Join-Path $ToolDir 'last-update.txt') -Value (Get-Date).ToString('yyyy-MM-dd')
        }

        $ff = Join-Path $ToolDir 'ffmpeg.exe'
        $fp = Join-Path $ToolDir 'ffprobe.exe'
        if (-not ((Test-Path -LiteralPath $ff) -and (Test-Path -LiteralPath $fp))) {
            $zipPath = Join-Path $ToolDir 'ffmpeg.zip'
            Get-VerifiedFile $ffBase $ffZip 'checksums.sha256' $zipPath
            $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
            try {
                foreach ($n in @('ffmpeg.exe', 'ffprobe.exe')) {
                    $entry = $zip.Entries | Where-Object { $_.FullName -like "*/bin/$n" } | Select-Object -First 1
                    if (-not $entry) { throw "압축 파일에 $n 이 없습니다." }
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $ToolDir $n), $true)
                }
            }
            finally { $zip.Dispose() }
            Remove-Item -LiteralPath $zipPath -Force
        }
        'OK'
    }
    catch { "ERR:$($_.Exception.Message)" }
}

function Test-ToolsReady {
    return (Test-Path -LiteralPath $YtDlp) -and (Test-Path -LiteralPath $Ffmpeg) -and (Test-Path -LiteralPath $Ffprobe)
}

function Test-UpdateDue {
    $last = [datetime]::MinValue
    if (Test-Path -LiteralPath $UpdateLog) {
        [void][datetime]::TryParse("$(Get-Content -LiteralPath $UpdateLog -TotalCount 1)", [ref]$last)
    }
    return ((Get-Date) - $last).TotalDays -ge 7
}

# ---------------------------------------------------------------- 작업 실행기
# 창이 멈추지 않도록 yt-dlp는 별도 프로세스로 돌리고, 타이머가 출력을 조금씩 읽어 옵니다.
# 한 번에 하나의 작업만 돌며, 다음 동작은 $script: 변수에 넣어 이어 갑니다.

$script:Job = $null
$script:Bg  = $null

# 윈도우 명령줄 규칙에 맞게 인자를 따옴표로 감쌉니다.
function Join-CmdArgs([string[]]$List) {
    $quoted = foreach ($a in $List) {
        if ($a -ne '' -and $a -notmatch '[\s"]') { $a }
        else { '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
    }
    return ($quoted -join ' ')
}

function Start-Tool([string[]]$ToolArgs, [scriptblock]$OnLine, [scriptblock]$OnExit) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $YtDlp
    $psi.Arguments = Join-CmdArgs (@('--ignore-config', '--encoding', 'utf-8', '--color', 'never') + $ToolArgs)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.WorkingDirectory = $ToolDir
    $proc = [Diagnostics.Process]::Start($psi)
    $script:Job = @{
        Proc   = $proc
        Out    = $proc.StandardOutput.ReadLineAsync()
        Err    = $proc.StandardError.ReadLineAsync()
        OnLine = $OnLine
        OnExit = $OnExit
    }
}

function Start-Background([scriptblock]$Script, [string]$Argument, [scriptblock]$OnDone) {
    $ps = [powershell]::Create()
    [void]$ps.AddScript($Script.ToString()).AddArgument($Argument)
    $script:Bg = @{ PS = $ps; Handle = $ps.BeginInvoke(); OnDone = $OnDone }
}

function Invoke-Tick {
    if ($script:Bg -and $script:Bg.Handle.IsCompleted) {
        $bg = $script:Bg
        $script:Bg = $null
        $result = 'ERR:알 수 없는 오류'
        try { $result = "$($bg.PS.EndInvoke($bg.Handle) | Select-Object -Last 1)" }
        catch { $result = "ERR:$($_.Exception.Message)" }
        $bg.PS.Dispose()
        & $bg.OnDone $result
    }

    $j = $script:Job
    if (-not $j) { return }
    $budget = 2000
    foreach ($key in @('Out', 'Err')) {
        $reader = if ($key -eq 'Out') { $j.Proc.StandardOutput } else { $j.Proc.StandardError }
        while ($j[$key] -and $j[$key].IsCompleted -and $budget -gt 0) {
            $line = $null
            try { $line = $j[$key].Result } catch { $line = $null }
            if ($null -eq $line) { $j[$key] = $null; break }
            $budget--
            try { & $j.OnLine $line } catch { Add-Log "처리 오류: $($_.Exception.Message)" }
            $j[$key] = $reader.ReadLineAsync()
        }
    }
    if (-not $j.Out -and -not $j.Err) {
        $j.Proc.WaitForExit()
        $code = $j.Proc.ExitCode
        $j.Proc.Dispose()
        $script:Job = $null
        & $j.OnExit $code
    }
}

function Stop-Job {
    if (-not $script:Job) { return }
    try {
        # yt-dlp가 띄운 ffmpeg까지 함께 끝냅니다. 받던 조각(.part)은 남아서 이어받기에 쓰입니다.
        Start-Process -FilePath 'taskkill.exe' -ArgumentList "/PID $($script:Job.Proc.Id) /T /F" -WindowStyle Hidden -Wait
    }
    catch { try { $script:Job.Proc.Kill() } catch { } }
}

# ---------------------------------------------------------------- 입력 정리

function Convert-KickUrl([string]$Text) {
    $uuid = '[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
    $t = "$Text".Trim().Trim('"')
    if ($t -match "^(?:https?://)?(?:www\.)?kick\.com/([\w-]+)/videos/($uuid)") {
        return "https://kick.com/$($Matches[1])/videos/$($Matches[2].ToLower())"
    }
    if ($t -match "^(?:https?://)?(?:www\.)?kick\.com/video/($uuid)") {
        return "https://kick.com/$($script:Settings.Channel)/videos/$($Matches[1].ToLower())"
    }
    if ($t -match '^(?:https?://)?(?:www\.)?kick\.com/([\w-]+)(?:/clips/|/?\?(?:[^#]+&)?clip=)(clip_[\w-]+)') {
        return "https://kick.com/$($Matches[1])/clips/$($Matches[2])"
    }
    return $null
}

# 1:23:45 / 23:45 / 90 형태를 초로 바꿉니다. 형식이 틀리면 -1입니다.
function Convert-Time([string]$Text) {
    $t = "$Text".Trim()
    if ($t -notmatch '^(?:(?:(\d{1,3}):)?([0-5]?\d):)?(\d{1,6})$') { return -1 }
    $parts = $t -split ':'
    if ($parts.Count -gt 1 -and [int]$parts[-1] -gt 59) { return -1 }
    $sec = 0
    foreach ($p in $parts) { $sec = $sec * 60 + [int]$p }
    return $sec
}

function Format-Clock([int]$Sec) {
    return '{0}:{1:00}:{2:00}' -f [math]::Floor($Sec / 3600), [math]::Floor(($Sec % 3600) / 60), ($Sec % 60)
}

function Format-FileTime([int]$Sec) {
    return '{0:00}h{1:00}m{2:00}s' -f [math]::Floor($Sec / 3600), [math]::Floor(($Sec % 3600) / 60), ($Sec % 60)
}

function ConvertTo-Number([string]$Text) {
    $v = 0.0
    $ok = [double]::TryParse(($Text -replace '[^\d.]', ''), [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture, [ref]$v)
    if ($ok) { return $v }
    return -1.0
}

# 'ID|날짜|길이|초|썸네일|제목' 한 줄을 목록 항목으로 바꿉니다.
function ConvertTo-VideoItem([string]$Line, [string]$Url) {
    $p = $Line -split '\|', 7
    if ($p.Count -lt 7 -or -not $p[1]) { return $null }
    if (-not $Url) { $Url = "https://kick.com/$($script:Settings.Channel)/videos/$($p[1])" }
    $sec = [int][math]::Floor([math]::Max(0, (ConvertTo-Number $p[4])))
    $thumb = $null
    if ($p[5] -match '^https?://') { $thumb = $p[5] }
    $title = $p[6].Trim()
    if (-not $title) { $title = '(제목 없음)' }
    return [pscustomobject]@{
        Url      = $Url
        Title    = $title
        Date     = $p[2]
        Duration = $p[3]
        Seconds  = $sec
        Thumb    = $thumb
    }
}

function Get-FriendlyError([string]$Line) {
    if (-not $Line) { return '알 수 없는 이유로 받지 못했습니다. 로그를 확인해 주세요.' }
    if ($Line -match '(?i)subscri') { return '구독자 전용 영상이라 받을 수 없습니다.' }
    if ($Line -match '(?i)404|not found|does not exist') { return '영상을 찾을 수 없습니다. 삭제됐거나 주소가 틀렸을 수 있어요.' }
    if ($Line -match '(?i)403|forbidden') { return '킥에서 접근을 막았습니다. 잠시 뒤에 다시 시도해 주세요.' }
    if ($Line -match '(?i)no space|errno 28') { return '저장할 드라이브의 공간이 부족합니다.' }
    if ($Line -match '(?i)timed out|connection|network|resolve') { return '인터넷 연결에 문제가 있습니다. 다시 시도해 주세요.' }
    return ($Line -replace '^ERROR:\s*', '')
}

# ---------------------------------------------------------------- 화면

$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="킥 다운로더" Width="1080" Height="720" MinWidth="900" MinHeight="620"
        WindowStartupLocation="CenterScreen" Background="#0B0E11"
        FontFamily="Segoe UI, Malgun Gothic" FontSize="13" Foreground="#E8EAED"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="#E8EAED"/>
      <Setter Property="Background" Value="#1F252D"/>
      <Setter Property="Padding" Value="16,9"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.7"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="AccentBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#53FC18"/>
      <Setter Property="Foreground" Value="#0B0E11"/>
      <Setter Property="FontWeight" Value="Bold"/>
    </Style>
    <Style x:Key="GhostBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#8B949E"/>
      <Setter Property="Padding" Value="10,6"/>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#0F1317"/>
      <Setter Property="Foreground" Value="#E8EAED"/>
      <Setter Property="BorderBrush" Value="#2D343D"/>
      <Setter Property="CaretBrush" Value="#E8EAED"/>
      <Setter Property="SelectionBrush" Value="#53FC18"/>
      <Setter Property="Padding" Value="12,9"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="8">
              <Grid Margin="{TemplateBinding Padding}">
                <TextBlock x:Name="hint" Text="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"
                           Foreground="#5F6873" Visibility="Collapsed" IsHitTestVisible="False"
                           VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
                <ScrollViewer x:Name="PART_ContentHost" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="Text" Value=""><Setter TargetName="hint" Property="Visibility" Value="Visible"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#53FC18"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="bd" Property="Opacity" Value="0.5"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Chip" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#C9D1D9"/>
      <Setter Property="Margin" Value="0,0,8,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="b" Background="#1F252D" BorderBrush="#2D343D" BorderThickness="1" CornerRadius="16" Padding="14,6">
              <ContentPresenter HorizontalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="#53FC18"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="b" Property="Background" Value="#53FC18"/>
                <Setter TargetName="b" Property="BorderBrush" Value="#53FC18"/>
                <Setter Property="Foreground" Value="#0B0E11"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="VideoItem" TargetType="ListBoxItem">
      <Setter Property="Foreground" Value="#E8EAED"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="b" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="10" Padding="8" Margin="0,0,0,6">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#1B2027"/></Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="b" Property="Background" Value="#1B2027"/>
                <Setter TargetName="b" Property="BorderBrush" Value="#53FC18"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/>
      <Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb">
                      <Border Background="#3A424C" CornerRadius="4"/>
                    </ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="8"/>
      <Setter Property="Foreground" Value="#53FC18"/>
      <Setter Property="Background" Value="#262C34"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" Background="{TemplateBinding Background}" CornerRadius="4"/>
              <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}" CornerRadius="4" HorizontalAlignment="Left"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#8B949E"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,16,0,8"/>
    </Style>
  </Window.Resources>

  <Grid Margin="22,18,22,20">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- 머리글 -->
    <DockPanel Grid.Row="0" Margin="0,0,0,16">
      <Border Width="38" Height="38" CornerRadius="10" Background="#53FC18" DockPanel.Dock="Left">
        <TextBlock Text="&#xE896;" FontFamily="Segoe MDL2 Assets" FontSize="18" Foreground="#0B0E11"
                   HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <StackPanel Margin="12,0,0,0" VerticalAlignment="Center">
        <TextBlock Text="킥 다운로더" FontSize="20" FontWeight="Bold"/>
        <TextBlock x:Name="SubTitle" Text="" Foreground="#8B949E" FontSize="12" Margin="0,1,0,0"/>
      </StackPanel>
    </DockPanel>

    <!-- 주소 입력 -->
    <Grid Grid.Row="1" Margin="0,0,0,16">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <TextBox x:Name="UrlBox" Tag="킥 다시보기나 클립 주소를 붙여넣고 Enter (예: https://kick.com/unikun52/videos/...)"/>
      <Button x:Name="FetchBtn" Grid.Column="1" Content="주소로 찾기" Style="{StaticResource AccentBtn}" Margin="10,0,0,0"/>
    </Grid>

    <!-- 본문 -->
    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="1.3*"/>
        <ColumnDefinition Width="16"/>
        <ColumnDefinition Width="1*" MinWidth="340"/>
      </Grid.ColumnDefinitions>

      <!-- 최근 다시보기 -->
      <Border Grid.Column="0" Background="#14181D" CornerRadius="14" Padding="14">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <DockPanel Margin="4,0,0,10">
            <Button x:Name="RefreshBtn" DockPanel.Dock="Right" Style="{StaticResource GhostBtn}">
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="&#xE72C;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center" Margin="0,0,6,0"/>
                <TextBlock Text="새로고침"/>
              </StackPanel>
            </Button>
            <TextBox x:Name="ChannelBox" DockPanel.Dock="Right" Width="170" Margin="0,0,6,0" Padding="10,6"
                     Tag="채널 아이디 입력 후 Enter" ToolTip="목록을 볼 킥 채널 아이디 (kick.com/ 뒤의 이름)"/>
            <TextBlock x:Name="ListTitle" Text="최근 다시보기" FontSize="15" FontWeight="SemiBold" VerticalAlignment="Center"
                       TextTrimming="CharacterEllipsis"/>
          </DockPanel>
          <ListBox x:Name="VideoList" Grid.Row="1" Background="Transparent" BorderThickness="0"
                   ItemContainerStyle="{StaticResource VideoItem}" HorizontalContentAlignment="Stretch"
                   ScrollViewer.HorizontalScrollBarVisibility="Disabled" VirtualizingPanel.ScrollUnit="Pixel">
            <ListBox.ItemTemplate>
              <DataTemplate>
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="136"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <Border Width="136" Height="76" CornerRadius="6" Background="#0F1317" ClipToBounds="True">
                    <Grid>
                      <TextBlock Text="&#xE714;" FontFamily="Segoe MDL2 Assets" FontSize="22" Foreground="#2D343D"
                                 HorizontalAlignment="Center" VerticalAlignment="Center"/>
                      <Image Source="{Binding Thumb}" Stretch="UniformToFill"/>
                      <Border Background="#CC000000" CornerRadius="4" Padding="5,1" Margin="5"
                              HorizontalAlignment="Right" VerticalAlignment="Bottom">
                        <TextBlock Text="{Binding Duration}" FontSize="11" Foreground="White"/>
                      </Border>
                    </Grid>
                  </Border>
                  <StackPanel Grid.Column="1" Margin="12,0,4,0" VerticalAlignment="Center">
                    <TextBlock Text="{Binding Title}" TextWrapping="Wrap" MaxHeight="38" TextTrimming="CharacterEllipsis" FontWeight="SemiBold"/>
                    <TextBlock Text="{Binding Date}" Foreground="#8B949E" FontSize="12" Margin="0,5,0,0"/>
                  </StackPanel>
                </Grid>
              </DataTemplate>
            </ListBox.ItemTemplate>
          </ListBox>
          <TextBlock x:Name="ListHint" Grid.Row="1" Text="" Foreground="#8B949E" TextWrapping="Wrap" TextAlignment="Center"
                     HorizontalAlignment="Center" VerticalAlignment="Center" Margin="20" IsHitTestVisible="False"/>
        </Grid>
      </Border>

      <!-- 받기 설정 -->
      <Border Grid.Column="2" Background="#14181D" CornerRadius="14" Padding="18">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel>
              <Border CornerRadius="10" Background="#0F1317" ClipToBounds="True" Height="180">
                <Grid>
                  <TextBlock x:Name="SelHint" Text="왼쪽 목록에서 영상을 고르거나&#x0a;위에 주소를 붙여넣으세요" Foreground="#5F6873"
                             TextAlignment="Center" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  <Image x:Name="SelThumb" Stretch="UniformToFill"/>
                </Grid>
              </Border>
              <TextBlock x:Name="SelTitle" Text="" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap" Margin="0,12,0,0"/>
              <TextBlock x:Name="SelMeta" Text="" Foreground="#8B949E" FontSize="12" Margin="0,4,0,0"/>

              <TextBlock Text="화질" Style="{StaticResource Label}"/>
              <WrapPanel>
                <RadioButton x:Name="Q0" GroupName="Quality" Content="최고 화질" Style="{StaticResource Chip}" IsChecked="True"/>
                <RadioButton x:Name="Q1080" GroupName="Quality" Content="1080p" Style="{StaticResource Chip}"/>
                <RadioButton x:Name="Q720" GroupName="Quality" Content="720p" Style="{StaticResource Chip}"/>
                <RadioButton x:Name="Q480" GroupName="Quality" Content="480p" Style="{StaticResource Chip}"/>
              </WrapPanel>

              <TextBlock Text="다운로드 속도" Style="{StaticResource Label}"/>
              <WrapPanel>
                <RadioButton x:Name="Speed4" GroupName="Speed" Content="보통" Style="{StaticResource Chip}" ToolTip="동시에 4개씩 받습니다"/>
                <RadioButton x:Name="Speed8" GroupName="Speed" Content="빠름" Style="{StaticResource Chip}" ToolTip="동시에 8개씩 받습니다"/>
                <RadioButton x:Name="Speed16" GroupName="Speed" Content="최대" Style="{StaticResource Chip}" ToolTip="동시에 16개씩 받습니다"/>
              </WrapPanel>
              <TextBlock Text="받다가 자꾸 끊기거나 오류가 나면 한 단계 낮춰 보세요." Foreground="#5F6873" FontSize="11" Margin="2,-2,0,0" TextWrapping="Wrap"/>

              <TextBlock Text="범위" Style="{StaticResource Label}"/>
              <WrapPanel>
                <RadioButton x:Name="RangeAll" GroupName="Range" Content="전체" Style="{StaticResource Chip}" IsChecked="True"/>
                <RadioButton x:Name="RangePart" GroupName="Range" Content="구간만" Style="{StaticResource Chip}"/>
              </WrapPanel>
              <Grid x:Name="RangePanel" Visibility="Collapsed" Margin="0,2,0,0">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBox x:Name="StartBox" Tag="시작 (예: 1:23:45)"/>
                <TextBlock Grid.Column="1" Text="~" Foreground="#8B949E" Margin="8,0" VerticalAlignment="Center"/>
                <TextBox x:Name="EndBox" Grid.Column="2" Tag="끝 (비우면 끝까지)"/>
              </Grid>

              <TextBlock Text="저장 폴더" Style="{StaticResource Label}"/>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Border Background="#0F1317" CornerRadius="8" Padding="12,9" BorderBrush="#2D343D" BorderThickness="1">
                  <TextBlock x:Name="SaveDirText" Text="" TextTrimming="CharacterEllipsis" Foreground="#C9D1D9"/>
                </Border>
                <Button x:Name="DirBtn" Grid.Column="1" Content="변경" Style="{StaticResource Btn}" Margin="8,0,0,0"/>
              </Grid>
              <TextBlock x:Name="FreeText" Text="" Foreground="#8B949E" FontSize="12" Margin="2,6,0,0"/>
            </StackPanel>
          </ScrollViewer>
          <Button x:Name="DownloadBtn" Grid.Row="1" Style="{StaticResource AccentBtn}" Margin="0,16,0,0" Padding="16,13" FontSize="15">
            <StackPanel Orientation="Horizontal">
              <TextBlock Text="&#xE896;" FontFamily="Segoe MDL2 Assets" VerticalAlignment="Center" Margin="0,0,8,0"/>
              <TextBlock Text="다운로드"/>
            </StackPanel>
          </Button>
        </Grid>
      </Border>
    </Grid>

    <!-- 진행 상황 -->
    <Border Grid.Row="3" Background="#14181D" CornerRadius="14" Padding="18,14" Margin="0,16,0,0">
      <StackPanel>
        <DockPanel>
          <StackPanel Orientation="Horizontal" DockPanel.Dock="Right">
            <Button x:Name="OpenFileBtn" Content="영상 열기" Style="{StaticResource Btn}" Margin="8,0,0,0" Visibility="Collapsed"/>
            <Button x:Name="OpenDirBtn" Content="폴더 열기" Style="{StaticResource Btn}" Margin="8,0,0,0"/>
            <Button x:Name="CancelBtn" Content="취소" Style="{StaticResource Btn}" Margin="8,0,0,0" Visibility="Collapsed"/>
            <Button x:Name="LogBtn" Content="로그" Style="{StaticResource GhostBtn}" Margin="8,0,0,0"/>
          </StackPanel>
          <StackPanel VerticalAlignment="Center">
            <TextBlock x:Name="StatusText" Text="준비 중..." FontSize="14" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="DetailText" Text="" Foreground="#8B949E" FontSize="12" Margin="0,3,0,0" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
        </DockPanel>
        <ProgressBar x:Name="ProgBar" Minimum="0" Maximum="100" Value="0" Margin="0,12,0,0"/>
        <TextBox x:Name="LogBox" Visibility="Collapsed" Height="140" Margin="0,12,0,0" IsReadOnly="True"
                 TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" VerticalContentAlignment="Top"
                 FontFamily="Consolas, Malgun Gothic" FontSize="11" Foreground="#8B949E"/>
      </StackPanel>
    </Border>
  </Grid>
</Window>
'@

$UiNames = @('SubTitle', 'UrlBox', 'FetchBtn', 'RefreshBtn', 'ChannelBox', 'ListTitle', 'VideoList', 'ListHint',
    'SelHint', 'SelThumb', 'SelTitle', 'SelMeta', 'Q0', 'Q1080', 'Q720', 'Q480', 'Speed4', 'Speed8', 'Speed16', 'RangeAll', 'RangePart',
    'RangePanel', 'StartBox', 'EndBox', 'SaveDirText', 'DirBtn', 'FreeText', 'DownloadBtn',
    'OpenFileBtn', 'OpenDirBtn', 'CancelBtn', 'LogBtn', 'StatusText', 'DetailText', 'ProgBar', 'LogBox')

$script:ui        = $null
$script:Selected  = $null
$script:LastFile  = $null
$script:LastError = $null
$script:Cancelled = $false
$script:Retried   = $false
$script:SectionLen  = 0
$script:MaxPct      = 0
$script:AfterUpdate = $null
$script:ListLines = $null
$script:InfoLine  = $null
$script:InfoUrl   = $null

$ColorOk   = '#53FC18'
$ColorErr  = '#FF6B6B'
$ColorText = '#E8EAED'

# ---- 화면 갱신 (화면 요소는 이 함수들에서만 직접 다룹니다)

function Set-Status([string]$Text, [string]$Color = $ColorText) {
    $ui.StatusText.Text = $Text
    $ui.StatusText.Foreground = $Color
}

function Set-Detail([string]$Text) { $ui.DetailText.Text = $Text }

function Set-Progress([double]$Percent) {
    $ui.ProgBar.IsIndeterminate = $false
    $ui.ProgBar.Opacity = 1
    $ui.ProgBar.Value = [math]::Max(0, [math]::Min(100, $Percent))
}

function Set-Waiting {
    $ui.ProgBar.IsIndeterminate = $true
    $ui.ProgBar.Opacity = 0.35
}

function Add-Log([string]$Line) {
    if ($null -eq $ui) { return }
    $ui.LogBox.AppendText("$Line`r`n")
    if ($ui.LogBox.Text.Length -gt 80000) { $ui.LogBox.Text = $ui.LogBox.Text.Substring($ui.LogBox.Text.Length - 50000) }
    $ui.LogBox.ScrollToEnd()
}

function Set-Busy([bool]$Busy) {
    foreach ($n in @('UrlBox', 'FetchBtn', 'RefreshBtn', 'ChannelBox', 'VideoList', 'DirBtn', 'DownloadBtn',
            'Q0', 'Q1080', 'Q720', 'Q480', 'Speed4', 'Speed8', 'Speed16', 'RangeAll', 'RangePart', 'StartBox', 'EndBox')) {
        $ui[$n].IsEnabled = -not $Busy
    }
}

function Show-Downloading([bool]$On) {
    $ui.CancelBtn.Visibility = if ($On) { 'Visible' } else { 'Collapsed' }
    if ($On) { $ui.OpenFileBtn.Visibility = 'Collapsed' }
}

function Show-FileButton {
    $show = $script:LastFile -and (Test-Path -LiteralPath $script:LastFile)
    $ui.OpenFileBtn.Visibility = if ($show) { 'Visible' } else { 'Collapsed' }
}

function Show-LogPanel { $ui.LogBox.Visibility = 'Visible' }

function Set-Image($Image, [string]$Url) {
    $Image.Source = $null
    if (-not $Url) { return }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.UriSource = [Uri]$Url
        $bmp.EndInit()
        $Image.Source = $bmp
    }
    catch { }
}

function Show-Selected($Item) {
    $script:Selected = $Item
    if (-not $Item) {
        $ui.SelTitle.Text = ''
        $ui.SelMeta.Text = ''
        $ui.SelHint.Visibility = 'Visible'
        $ui.SelThumb.Source = $null
        return
    }
    $ui.SelHint.Visibility = 'Collapsed'
    Set-Image $ui.SelThumb $Item.Thumb
    $ui.SelTitle.Text = $Item.Title
    $meta = @($Item.Date, $Item.Duration) | Where-Object { $_ }
    $ui.SelMeta.Text = $meta -join '  ·  '
}

function Show-List($Items) {
    $ui.VideoList.ItemsSource = $Items
    $ui.ListHint.Text = ''
}

function Show-ListHint([string]$Text) {
    $ui.VideoList.ItemsSource = $null
    $ui.ListHint.Text = $Text
}

function Show-SaveDir {
    $ui.SaveDirText.Text = $script:Settings.SaveDir
    $ui.SaveDirText.ToolTip = $script:Settings.SaveDir
    try {
        $drive = New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($script:Settings.SaveDir))
        $gb = [math]::Round($drive.AvailableFreeSpace / 1GB, 1)
        if ($gb -lt 50) {
            $ui.FreeText.Text = "남은 공간 ${gb}GB  ·  긴 방송은 부족할 수 있어요"
            $ui.FreeText.Foreground = '#FFB454'
        }
        else {
            $ui.FreeText.Text = "남은 공간 ${gb}GB"
            $ui.FreeText.Foreground = '#8B949E'
        }
    }
    catch { $ui.FreeText.Text = '' }
}

function Show-Channel {
    $ui.SubTitle.Text = "$($script:Settings.Channel) 채널  ·  다시보기와 클립을 mp4로 저장"
    $ui.ListTitle.Text = "$($script:Settings.Channel) 최근 다시보기"
    $ui.ChannelBox.Text = $script:Settings.Channel
}

function Get-ChannelInput { return $ui.ChannelBox.Text }

function Show-Speed {
    $ui["Speed$($script:Settings.Connections)"].IsChecked = $true
}

function Set-Speed([int]$Count) {
    if ($script:Settings.Connections -eq $Count) { return }
    $script:Settings.Connections = $Count
    Save-Settings
}

function Get-Options {
    $height = 0
    if ($ui.Q1080.IsChecked) { $height = 1080 }
    elseif ($ui.Q720.IsChecked) { $height = 720 }
    elseif ($ui.Q480.IsChecked) { $height = 480 }
    $opt = @{ Height = $height; Section = $null; Error = $null }
    if ($ui.RangePart.IsChecked) {
        $startText = $ui.StartBox.Text.Trim()
        $endText = $ui.EndBox.Text.Trim()
        $start = if ($startText) { Convert-Time $startText } else { 0 }
        $end = if ($endText) { Convert-Time $endText } else { -1 }
        if ($start -lt 0 -or ($endText -and $end -lt 0)) { $opt.Error = '시간은 1:23:45 처럼 입력해 주세요.' }
        elseif ($end -ge 0 -and $end -le $start) { $opt.Error = '끝 시간이 시작 시간보다 뒤여야 합니다.' }
        elseif ($start -gt 0 -or $end -ge 0) { $opt.Section = @{ Start = $start; End = $end } }
    }
    return $opt
}

# ---------------------------------------------------------------- 동작

function Start-Startup {
    Read-Settings
    Show-Channel
    Show-Speed
    Show-SaveDir
    Show-Selected $null
    if (Test-ToolsReady) { Resume-Startup; return }

    Set-Busy $true
    Set-Waiting
    Set-Status '처음 실행이라 필요한 도구(yt-dlp, ffmpeg)를 받는 중입니다...'
    Set-Detail '공식 GitHub에서 받고 파일이 맞는지 검사합니다. 몇 분 걸릴 수 있어요.'
    Show-ListHint '도구를 준비하는 중입니다...'
    Start-Background $InstallScript $ToolDir {
        param($result)
        if ($result -eq 'OK') { Resume-Startup; return }
        Set-Progress 0
        Set-Status "도구를 받지 못했습니다: $($result -replace '^ERR:', '')" $ColorErr
        Set-Detail '인터넷 연결을 확인하고 프로그램을 다시 실행해 주세요.'
        Show-ListHint '도구가 없어 목록을 불러올 수 없습니다.'
        Add-Log $result
    }
}

function Resume-Startup {
    if (Test-UpdateDue) { Start-Update { Start-ListLoad } }
    else { Start-ListLoad }
}

function Start-Update([scriptblock]$Then) {
    $script:AfterUpdate = $Then
    Set-Busy $true
    Set-Waiting
    Set-Status 'yt-dlp 새 버전을 확인하는 중입니다...'
    Set-Detail ''
    Start-Tool @('-U') { param($line) Add-Log $line } {
        param($code)
        if ($code -eq 0) { Set-Content -LiteralPath $UpdateLog -Value (Get-Date).ToString('yyyy-MM-dd') }
        $next = $script:AfterUpdate
        $script:AfterUpdate = $null
        Set-Busy $false
        Set-Progress 0
        if ($next) { & $next }
    }
}

# 채널 칸에 입력한 아이디가 바뀌었으면 저장한 뒤 목록을 다시 불러옵니다.
function Update-Channel {
    if ($script:Job) { return }
    $text = "$(Get-ChannelInput)".Trim().ToLower()
    if ($text -match '^(?:https?://)?(?:www\.)?kick\.com/([\w-]+)') { $text = $Matches[1].ToLower() }
    if ($text -notmatch '^[\w-]+$') {
        Set-Status '채널 아이디는 영문, 숫자, -, _ 만 쓸 수 있어요. (예: unikun52)' $ColorErr
        Show-Channel
        return
    }
    if ($text -ne $script:Settings.Channel) {
        $script:Settings.Channel = $text
        Save-Settings
        Show-Channel
    }
    Start-ListLoad
}

function Start-ListLoad {
    if ($script:Job) { return }
    $ch = $script:Settings.Channel
    $script:ListLines = New-Object System.Collections.Generic.List[string]
    Set-Busy $true
    Set-Waiting
    Set-Status "$ch 채널의 최근 다시보기를 불러오는 중입니다..."
    Set-Detail ''
    Show-ListHint '불러오는 중...'
    $fmt = 'ITEM|%(id)s|%(timestamp+32400>%Y-%m-%d %H:%M|)s|%(duration>%H:%M:%S|)s|%(duration|0)s|%(thumbnails.-1.url|)s|%(title)s'
    Start-Tool @('--no-warnings', '--flat-playlist', '-I', "1:$ListCount", '--print', $fmt, "https://kick.com/$ch/videos") {
        param($line)
        if ($line.StartsWith('ITEM|')) { $script:ListLines.Add($line) } else { Add-Log $line }
    } {
        param($code)
        Set-Busy $false
        Set-Progress 0
        $items = New-Object System.Collections.ArrayList
        foreach ($l in $script:ListLines) {
            $item = ConvertTo-VideoItem $l $null
            if ($item) { [void]$items.Add($item) }
        }
        if ($items.Count -gt 0) {
            Show-List $items
            Set-Status '받을 영상을 고르세요.'
            Set-Detail "최근 다시보기 $($items.Count)개를 불러왔습니다. 두 번 클릭하면 바로 받습니다."
        }
        else {
            Show-ListHint "목록을 불러오지 못했습니다.`n킥에서 영상 주소를 복사해 위에 붙여넣어 주세요."
            Set-Status '목록을 불러오지 못했습니다.' $ColorErr
            Set-Detail '주소를 붙여넣으면 바로 받을 수 있어요. 자세한 내용은 로그를 확인해 주세요.'
        }
    }
}

function Start-UrlLookup([string]$Text) {
    if ($script:Job) { return }
    $url = Convert-KickUrl $Text
    if (-not $url) {
        Set-Status '킥 다시보기나 클립 주소가 아닙니다. 주소를 다시 확인해 주세요.' $ColorErr
        Set-Detail '예: https://kick.com/unikun52/videos/... 또는 .../clips/clip_...'
        return
    }
    $script:InfoUrl = $url
    $script:InfoLine = $null
    $script:LastError = $null
    Set-Busy $true
    Set-Waiting
    Set-Status '영상 정보를 확인하는 중입니다...'
    Set-Detail $url
    $fmt = 'INFO|%(id)s|%(timestamp+32400>%Y-%m-%d %H:%M|)s|%(duration>%H:%M:%S|)s|%(duration|0)s|%(thumbnail|)s|%(title)s'
    Start-Tool @('--no-warnings', '--no-playlist', '--skip-download', '--print', $fmt, $url) {
        param($line)
        if ($line.StartsWith('INFO|')) { $script:InfoLine = $line }
        else {
            Add-Log $line
            if ($line -match '^ERROR:') { $script:LastError = $line }
        }
    } {
        param($code)
        Set-Busy $false
        Set-Progress 0
        $item = $null
        if ($script:InfoLine) { $item = ConvertTo-VideoItem $script:InfoLine $script:InfoUrl }
        if ($item) {
            Show-Selected $item
            Set-Status '화질과 범위를 고르고 다운로드를 누르세요.'
            Set-Detail ''
        }
        else {
            Set-Status (Get-FriendlyError $script:LastError) $ColorErr
            Set-Detail ''
        }
        $script:LastError = $null
    }
}

function Start-Download {
    if ($script:Job) { return }
    $sel = $script:Selected
    if (-not $sel) {
        Set-Status '먼저 받을 영상을 고르세요.' $ColorErr
        return
    }
    $opt = Get-Options
    if ($opt.Error) {
        Set-Status $opt.Error $ColorErr
        return
    }
    $dir = $script:Settings.SaveDir
    try { if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir) } }
    catch {
        Set-Status "저장 폴더를 만들 수 없습니다: $dir" $ColorErr
        return
    }

    $name = '[%(timestamp+32400>%Y-%m-%d)s] %(title).80s [%(height)sp] [%(id)s]'
    $toolArgs = @(
        '--no-playlist', '--windows-filenames', '--ffmpeg-location', $ToolDir, '-P', $dir,
        '-N', "$($script:Settings.Connections)", '--continue',
        '--retries', '20', '--fragment-retries', '50', '--retry-sleep', 'fragment:exp=1:20',
        '--abort-on-unavailable-fragments',
        '--merge-output-format', 'mp4', '--remux-video', 'mp4',
        # 진행률은 0.5초마다 한 번만 출력합니다. 너무 자주 출력하면 창이 따라가지 못해 다운로드까지 느려집니다.
        '--newline', '--progress', '--no-quiet', '--progress-delta', '0.5',
        '--progress-template', 'download:PROG|%(progress._percent)s|%(progress._speed_str)s|%(progress._eta_str)s|%(progress._downloaded_bytes_str)s|%(progress._total_bytes_estimate_str)s',
        '--print', 'after_move:DONE|%(filepath)s'
    )
    if ($opt.Height -gt 0) { $toolArgs += @('-S', "res:$($opt.Height)") }
    $script:SectionLen = 0
    if ($opt.Section) {
        $s = $opt.Section
        $endText = 'inf'
        $endName = 'end'
        if ($s.End -ge 0) {
            $endText = "$($s.End)"
            $endName = Format-FileTime $s.End
            $script:SectionLen = $s.End - $s.Start
        }
        elseif ($sel.Seconds -gt $s.Start) { $script:SectionLen = $sel.Seconds - $s.Start }
        $toolArgs += @('--download-sections', "*$($s.Start)-$endText")
        $name += " [$(Format-FileTime $s.Start)-$endName]"
    }
    $toolArgs += @('-o', "$name.%(ext)s", $sel.Url)

    $script:LastFile = $null
    $script:LastError = $null
    $script:Cancelled = $false
    $script:MaxPct = 0
    Set-Busy $true
    Show-Downloading $true
    Set-Progress 0
    if ($opt.Section -and $script:SectionLen -le 0) { Set-Waiting }
    $what = if ($opt.Section) { '구간을' } else { '영상을' }
    Set-Status "$what 받는 중입니다..."
    Set-Detail $sel.Title
    Add-Log "---- 다운로드 시작: $($sel.Url)"

    Start-Tool $toolArgs {
        param($line)
        if ($line.StartsWith('PROG|')) {
            $p = $line.Split('|')
            $pct = ConvertTo-Number $p[1]
            # 여러 조각을 동시에 받으면 추정치가 잠깐 뒤로 갈 때가 있어서, 진행률은 앞으로만 움직입니다.
            if ($pct -ge $script:MaxPct) {
                $script:MaxPct = $pct
                Set-Progress $pct
                Set-Status ('받는 중  {0:0.0}%' -f $pct)
            }
            if ($p.Count -ge 6) {
                $parts = @()
                if ($p[2].Trim() -and $p[2] -notmatch 'Unknown|NA') { $parts += $p[2].Trim() }
                if ($p[3].Trim() -and $p[3] -notmatch 'Unknown|NA') { $parts += "남은 시간 $($p[3].Trim())" }
                if ($p[4].Trim() -and $p[4] -notmatch 'NA') { $parts += "$($p[4].Trim()) / 약 $($p[5].Trim())" }
                Set-Detail ($parts -join '   ·   ')
            }
        }
        elseif ($line.StartsWith('DONE|')) { $script:LastFile = $line.Substring(5).Trim() }
        elseif ($line -match 'time=(\d+):(\d\d):(\d\d(?:\.\d+)?)') {
            $sec = [int]$Matches[1] * 3600 + [int]$Matches[2] * 60 + (ConvertTo-Number $Matches[3])
            if ($script:SectionLen -gt 0 -and $sec -ge 0) {
                $pct = [math]::Min(100, 100.0 * $sec / $script:SectionLen)
                $script:MaxPct = [math]::Max($script:MaxPct, $pct)
                Set-Progress $pct
                Set-Status ('구간 받는 중  {0:0.0}%' -f $pct)
            }
            Set-Detail "받은 길이 $(Format-Clock ([int]$sec))"
        }
        elseif ($line -notmatch '^\s*(frame=|size=)') {
            Add-Log $line
            if ($line -match '^ERROR:') { $script:LastError = $line }
            if ($line -match '^\[(Merger|FixupM3u8|VideoRemuxer|FixupTimestamp|FixupDuplicateMoov)\]') {
                Set-Status '마무리하는 중입니다...'
            }
        }
    } {
        param($code)
        if ($script:Cancelled) {
            $script:Retried = $false
            Set-Busy $false
            Show-Downloading $false
            Set-Status '취소했습니다.'
            Set-Detail '전체 받기는 같은 화질로 다시 받으면 이어서 받습니다.'
            return
        }
        if ($code -eq 0) {
            $script:Retried = $false
            Set-Busy $false
            Show-Downloading $false
            Set-Progress 100
            Set-Status '다운로드 완료!' $ColorOk
            if ($script:LastFile) { Set-Detail ([IO.Path]::GetFileName($script:LastFile)) }
            Show-FileButton
            Show-SaveDir
            try { [System.Media.SystemSounds]::Asterisk.Play() } catch { }
            return
        }
        if (-not $script:Retried) {
            # 킥 쪽 변경으로 실패하는 경우가 많아서, 업데이트한 뒤 한 번 더 시도합니다.
            $script:Retried = $true
            Show-Downloading $false
            Add-Log '---- 실패해서 yt-dlp를 업데이트하고 다시 시도합니다.'
            Start-Update { Start-Download }
            return
        }
        $script:Retried = $false
        Set-Busy $false
        Show-Downloading $false
        Set-Status (Get-FriendlyError $script:LastError) $ColorErr
        Set-Detail '전체 받기가 끊긴 경우 다시 누르면 이어서 받습니다.'
        Show-LogPanel
    }
}

function Select-SaveDir {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '영상을 저장할 폴더를 고르세요.'
    if (Test-Path -LiteralPath $script:Settings.SaveDir) { $dlg.SelectedPath = $script:Settings.SaveDir }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $script:Settings.SaveDir = $dlg.SelectedPath
        Save-Settings
        Show-SaveDir
    }
    $dlg.Dispose()
}

function Open-SaveDir {
    $dir = $script:Settings.SaveDir
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir) }
    Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$dir`""
}

function Open-LastFile {
    if ($script:LastFile -and (Test-Path -LiteralPath $script:LastFile)) {
        Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$($script:LastFile)`""
    }
}

# ---------------------------------------------------------------- 시작

function Start-Gui {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $script:Window = [Windows.Markup.XamlReader]::Parse($Xaml)
    $script:ui = @{}
    foreach ($n in $UiNames) {
        $el = $script:Window.FindName($n)
        if (-not $el) { throw "화면 요소 $n 을 찾지 못했습니다." }
        $script:ui[$n] = $el
    }

    $ui.FetchBtn.Add_Click({ Start-UrlLookup $ui.UrlBox.Text })
    $ui.UrlBox.Add_KeyDown({
        param($s, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Return) { Start-UrlLookup $ui.UrlBox.Text }
    })
    $ui.RefreshBtn.Add_Click({ Update-Channel })
    $ui.ChannelBox.Add_KeyDown({
        param($s, $e)
        if ($e.Key -eq [System.Windows.Input.Key]::Return) { Update-Channel }
    })
    $ui.VideoList.Add_SelectionChanged({
        if ($ui.VideoList.SelectedItem) { Show-Selected $ui.VideoList.SelectedItem }
    })
    $ui.VideoList.Add_MouseDoubleClick({
        if ($ui.VideoList.SelectedItem) { $script:Retried = $false; Start-Download }
    })
    $ui.Speed4.Add_Checked({ Set-Speed 4 })
    $ui.Speed8.Add_Checked({ Set-Speed 8 })
    $ui.Speed16.Add_Checked({ Set-Speed 16 })
    $ui.RangePart.Add_Checked({ $ui.RangePanel.Visibility = 'Visible' })
    $ui.RangeAll.Add_Checked({ $ui.RangePanel.Visibility = 'Collapsed' })
    $ui.DirBtn.Add_Click({ Select-SaveDir })
    $ui.DownloadBtn.Add_Click({ $script:Retried = $false; Start-Download })
    $ui.CancelBtn.Add_Click({
        $script:Cancelled = $true
        Set-Status '취소하는 중입니다...'
        Stop-Job
    })
    $ui.OpenDirBtn.Add_Click({ Open-SaveDir })
    $ui.OpenFileBtn.Add_Click({ Open-LastFile })
    $ui.LogBtn.Add_Click({
        $ui.LogBox.Visibility = if ($ui.LogBox.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' }
    })

    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(120)
    $script:Timer.Add_Tick({
        try { Invoke-Tick }
        catch {
            Add-Log "오류: $($_.Exception.Message)"
            Set-Status "오류가 났습니다: $($_.Exception.Message)" $ColorErr
            Set-Busy $false
        }
    })

    $script:Window.Add_ContentRendered({
        try { Start-Startup }
        catch { Set-Status "시작하지 못했습니다: $($_.Exception.Message)" $ColorErr }
        $script:Timer.Start()
    })
    $script:Window.Add_Closing({
        param($s, $e)
        if ($script:Job) {
            $answer = [System.Windows.MessageBox]::Show(
                "작업이 진행 중입니다. 종료할까요?`n(전체 받기는 다음에 이어서 받을 수 있어요)",
                '킥 다운로더', 'YesNo', 'Question')
            if ($answer -ne 'Yes') { $e.Cancel = $true; return }
            $script:Cancelled = $true
            Stop-Job
        }
        $script:Timer.Stop()
        Save-Settings
    })

    [void]$script:Window.ShowDialog()
}

if ($env:KICKDL_TEST -ne '1') {
    try { Start-Gui }
    catch {
        $msg = $_ | Out-String
        try { Set-Content -LiteralPath $ErrorLogFile -Value $msg -Encoding UTF8 } catch { }
        Add-Type -AssemblyName PresentationFramework
        [void][System.Windows.MessageBox]::Show("프로그램을 시작하지 못했습니다.`n`n$($_.Exception.Message)`n`n자세한 내용: $ErrorLogFile", '킥 다운로더')
        exit 1
    }
}
