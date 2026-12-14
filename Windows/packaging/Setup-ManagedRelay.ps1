$ErrorActionPreference='Stop'
if (Get-Process -Name myDrive -ErrorAction SilentlyContinue) {throw 'Wait for transfers to finish, quit myDrive from the tray, then run setup again.'}
$target=Get-Content -Raw "$PSScriptRoot\target.json" | ConvertFrom-Json
if (!$target.computer -or $env:COMPUTERNAME -ne $target.computer) {throw 'Run this setup on the designated relay computer only.'}
$core="$PSScriptRoot\app\mydrive-core.exe"
$base="$env:LOCALAPPDATA\myDrive"
$main="$base\Blip"
$aux="$main\standby"
$install="$env:LOCALAPPDATA\Programs\myDrive"
$pfile="$base\preferences.json"
$rfile="$aux\route.json"
$prefs=[pscustomobject]@{}
if(Test-Path $pfile){$prefs=Get-Content -Raw -Encoding UTF8 $pfile | ConvertFrom-Json}
$expected=$target.primary.Split(':')[0]
$alternate=[bool]$prefs.BlipAlternateProfile
if($alternate){$main="$base\Blip\alternate"}
if(!$target.primaryEmail -or $target.sources.Count -ne 1 -or $target.sources[0].Split(':')[0] -ne $expected){throw 'Invalid enrollment settings.'}
if(Test-Path $rfile){
 $old=Get-Content -Raw $rfile|ConvertFrom-Json
 if($old.destination -ne $target.destination){throw 'A different relay already exists.'}
}
function Invoke-BlipCommand($verb,$folder,$data='', $extra=@()){
 $raw=$data | & $core --blip-engine $verb --profile $folder @extra
 $reply=$raw | ConvertFrom-Json
 if(!$reply.ok -and !$reply.status.ok){throw "Blip $verb failed. $($reply.error)"}
 return $reply
}
function Start-BlipHost($verb,$folder){
 $proc=New-Object System.Diagnostics.Process
 $proc.StartInfo.FileName=$core
 $proc.StartInfo.Arguments="--blip-engine $verb --profile ""$folder"""
 $proc.StartInfo.UseShellExecute=$false
 $proc.StartInfo.CreateNoWindow=$true
 $proc.StartInfo.RedirectStandardInput=$true
 $proc.StartInfo.RedirectStandardOutput=$true
 [void]$proc.Start()
 try {
  $line=$proc.StandardOutput.ReadLineAsync()
  if(!$line.Wait(30000) -or ($line.Result|ConvertFrom-Json).event -ne 'host_ready'){throw 'Could not start the myDrive receiver. Quit myDrive and retry.'}
  return $proc
 } catch { $proc.StandardInput.Close(); throw }
}
function Stop-BlipHost($proc){
 if($proc -and !$proc.HasExited){$proc.StandardInput.WriteLine('STOP');$proc.StandardInput.Close();if(!$proc.WaitForExit(15000)){throw 'Blip is still closing. Retry shortly.'}}
}
function Save-Settings($path,$obj){
 $tmp="$path.$([guid]::NewGuid()).tmp"
 [IO.File]::WriteAllText($tmp,($obj|ConvertTo-Json -Depth 64),(New-Object Text.UTF8Encoding($false)))
 if(Test-Path $path){[IO.File]::Replace($tmp,$path,"$path.$([guid]::NewGuid()).bak")}else{[IO.File]::Move($tmp,$path)}
}
function Connect-ManagedAccount($folder,$email,$label){
 Write-Host "Sending a Blip sign-in code to $label."
 $null=Invoke-BlipCommand login $folder $email
 $secret=Read-Host "Enter the code for $label" -AsSecureString
 try {return Invoke-BlipCommand verify $folder ([Net.NetworkCredential]::new('',$secret).Password.Trim())}
 finally {$secret.Dispose()}
}
Write-Host 'Checking the myDrive account on this computer...'
$null=Invoke-BlipCommand import-engine $main '' @('--',"$PSScriptRoot\blip-jni.dll")
$localReceiver=$null
$receiver=$null
try {
 $null=Invoke-BlipCommand init $main '' @('--name',$env:COMPUTERNAME)
 $localReceiver=Start-BlipHost serve $main
 $primary=Invoke-BlipCommand status $main
 if($primary.authenticated -and $primary.user_id -ne $expected -and !$alternate -and !$old){
  Write-Host 'Preserving the existing account and using a separate myDrive profile.'
  Stop-BlipHost $localReceiver
  $localReceiver=$null
  $alternate=$true
  $main="$base\Blip\alternate"
  $null=Invoke-BlipCommand init $main '' @('--name',$env:COMPUTERNAME)
  $localReceiver=Start-BlipHost serve $main
  $primary=Invoke-BlipCommand status $main
 }
 if(!$primary.authenticated){$primary=Connect-ManagedAccount $main $target.primaryEmail 'your phone account (local device)'}
 if(!$primary.authenticated -or $primary.user_id -ne $expected -or !$primary.device_id -or $primary.desktop_session){throw 'The myDrive profile does not match your iPhone account.'}
 $owner=$primary.user_id+':'+$primary.device_id
 if($owner -in $target.sources -or ($old -and $old.primary -ne $owner)){throw 'Unexpected local device or existing relay. Settings preserved.'}
 Write-Host 'Local account verified. Checking the relay account...'
 $null=Invoke-BlipCommand init $aux '' @('--name',"$env:COMPUTERNAME standby")
 $receiver=Start-BlipHost serve $aux
 $id=Invoke-BlipCommand status $aux
 if(!$id.authenticated){$id=Connect-ManagedAccount $aux $target.email 'the destination mailbox (relay)'}
 $peer=$id.user_id+':'+$id.device_id
 if(!$id.authenticated -or !$id.device_id -or $id.user_id -ne $target.destination.Split(':')[0] -or $peer -in @($target.destination,$target.preferred) -or ($old -and $old.receiver -ne $peer)){throw 'Unexpected standby identity.'}
 $route=@{primary=$owner;receiver=$peer;destination=$target.destination;sources=@($target.sources)}
} finally {try{Stop-BlipHost $receiver}finally{Stop-BlipHost $localReceiver}}
if(Get-Process -Name myDrive -ErrorAction SilentlyContinue){throw 'Quit myDrive before finishing setup.'}
if($prefs.BlipAutoOpenAccount -ne $primary.user_id){
 foreach($field in @('BlipAutoReceivePeers','BlipAutoOpenPeers','BlipAutoClipboardPeers')){
  $prefs|Add-Member -Force -NotePropertyName $field -NotePropertyValue @()
 }
 $prefs|Add-Member -Force -NotePropertyName BlipPhoneRoute -NotePropertyValue $null
}
$values=@{BlipAutoConnectDesktop=$true;BlipSeparateProfile=$true;BlipAlternateProfile=$alternate;BlipRelayEnabled=$true;BlipPhoneHandoffEnabled=$false;BlipAutoOpenAccount=$primary.user_id;BlipAutoReceivePeers=@(@($prefs.BlipAutoReceivePeers)+@($target.sources)|Where-Object {$_}|Select-Object -Unique)}
foreach($key in $values.Keys){$prefs|Add-Member -Force -NotePropertyName $key -NotePropertyValue $values[$key]}
if(Test-Path "$install\myDrive.exe"){
 if([version](Get-Item "$install\myDrive.dll").VersionInfo.FileVersion -gt [version]'0.4.121.0'){throw 'Newer version installed. Keep it and contact setup support.'}
 Copy-Item -LiteralPath $install -Destination "$install.backup-$([guid]::NewGuid())" -Recurse
}
New-Item -ItemType Directory -Force $install|Out-Null
Copy-Item "$PSScriptRoot\app\*" $install -Recurse -Force
Save-Settings $rfile $route
Save-Settings $pfile $prefs
$run='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
New-ItemProperty -Path $run -Name myDrive -Value ('"'+$install+'\myDrive.exe" --background --smb-tray') -PropertyType String -Force|Out-Null
Start-Process "$install\myDrive.exe" -ArgumentList '--background' -WindowStyle Hidden
for($i=0;$i -lt 20;$i++){
 Start-Sleep -Seconds 2
 $active=& $core --blip-engine status --profile $main 2>$null | ConvertFrom-Json
 $check=& $core --blip-engine status --profile $aux 2>$null | ConvertFrom-Json
 if($active.authenticated -and ($active.user_id+':'+$active.device_id) -eq $owner -and $check.authenticated -and ($check.user_id+':'+$check.device_id) -eq $peer -and $check.native_auto_accept_disabled){
  Write-Host "Relay is running. Confirm device ending $($peer.Substring($peer.Length-6)) on the destination."
  exit 0
 }
}
throw 'Settings saved. Unable to confirm the running standby. Check myDrive on WINDOWS.'
