# Run inside the affected DSH workspace-write PowerShell session. No ACL changes.
[CmdletBinding()]
param([string]$Workspace = (Get-Location).ProviderPath, [string[]]$Projects = @(), [switch]$Probe)
$ErrorActionPreference = 'Stop'
if (-not ('DshWorkspaceReadOnly' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Security.AccessControl;
using System.ComponentModel;
public static class DshWorkspaceReadOnly {
 [DllImport("advapi32.dll", SetLastError=true)] static extern bool GetTokenInformation(IntPtr token,int cls,IntPtr buf,int size,out int needed);
 [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern uint GetNamedSecurityInfoW(string path,int kind,uint info,IntPtr user,IntPtr group,IntPtr dacl,out IntPtr sacl,out IntPtr sd);
 [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr p);
 public static string[] Token(IntPtr token, int cls) {
  int size; GetTokenInformation(token,cls,IntPtr.Zero,0,out size);
  if(size<=0) throw new Win32Exception(Marshal.GetLastWin32Error());
  IntPtr p=Marshal.AllocHGlobal(size);
  try {
   if(!GetTokenInformation(token,cls,p,size,out size)) throw new Win32Exception(Marshal.GetLastWin32Error());
   int n=cls==25?1:Marshal.ReadInt32(p); string[] result=new string[n];
   for(int i=0;i<n;i++) result[i]=new SecurityIdentifier(Marshal.ReadIntPtr(p,cls==25?0:IntPtr.Size*(1+2*i))).Value;
   return result;
  } finally { Marshal.FreeHGlobal(p); }
 }
 public static string Label(string path) {
  IntPtr acl,sd; uint rc=GetNamedSecurityInfoW(path,1,0x10,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,out acl,out sd);
  if(rc!=0) return "UNKNOWN Win32="+rc;
  try {
   if(acl==IntPtr.Zero) return "No explicit or inherited label returned";
   int n=(ushort)Marshal.ReadInt16(acl,4); int offset=8;
   for(int i=0;i<n;i++) {
    if(Marshal.ReadByte(acl,offset)==17) return new SecurityIdentifier(IntPtr.Add(acl,offset+8)).Value+" flags="+Marshal.ReadByte(acl,offset+1)+" policy="+Marshal.ReadInt32(acl,offset+4);
    offset+=(ushort)Marshal.ReadInt16(acl,offset+2);
   }
   return "No explicit or inherited label returned";
  } finally { LocalFree(sd); }
 }
}
'@
}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
try {
 $level=[DshWorkspaceReadOnly]::Token($identity.Token,25)
 $restricted=@([DshWorkspaceReadOnly]::Token($identity.Token,11))
} finally { $identity.Dispose() }
$root=(Resolve-Path -LiteralPath $Workspace).ProviderPath
$expected=$null
if ($env:DSH_NODE_EXECUTABLE -and (Test-Path -LiteralPath $env:DSH_NODE_EXECUTABLE -PathType Leaf)) {
 $expected=& $env:DSH_NODE_EXECUTABLE -e 'const p=require(`node:fs`).realpathSync.native(process.argv[1]);const h=require(`node:crypto`).createHash(`sha256`).update(p).digest();console.log(`S-1-4-${h.readUInt32LE(0)%1073741823+1}-${h.readUInt32LE(4)%1073741823+1}`)' $root
 if ($LASTEXITCODE) { $expected=$null }
}
[pscustomobject]@{Workspace=$root;PowerShell=$PSVersionTable.PSVersion.ToString();Integrity=$level -join ',';RestrictedSids=$restricted -join ',';ExpectedRootSid=$expected;RootSidInToken=if($expected){$restricted -contains $expected}else{'unknown'}} | Format-List
foreach($relative in @('.')+$Projects) {
 try {
  $dir=$root
  if ($relative -ne '.') {
   foreach($segment in ($relative -split '[\\/]')) {
    if (!$segment -or $segment -in '.','..' -or $segment -match '[:*?]|[ .]$') {throw 'Use a relative project directory inside the workspace.'}
    $item=Get-Item -LiteralPath (Join-Path $dir $segment) -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {throw 'Skipped link or non-directory.'}
    $dir=$item.FullName
   }
  }
  $acl=Get-Acl -LiteralPath $dir
  $rules=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {$_.IdentityReference.Value -like 'S-1-4-*'})
  $canCreate=@($rules | Where-Object {$_.IdentityReference.Value -in $restricted -and $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band 4) -and !($_.PropagationFlags -band 2)})
  $result='not requested'
  if($Probe){
   $leaf='.dsh-check-'+[guid]::NewGuid().ToString('N'); $path=Join-Path $dir $leaf; $created=$false; $file=Join-Path $path 'probe.txt'; $written=$false
   try {
    $null=New-Item -Path $path -ItemType Directory -ErrorAction Stop; $created=$true
    [IO.File]::WriteAllText($file,'probe'); $written=$true; $result='mkdir + write OK'
   } catch { $result=if($created){'write failed: '+$_.Exception.Message}else{'mkdir failed: '+$_.Exception.Message} }
   finally {
    if($created -and (Resolve-Path -LiteralPath $path).ProviderPath -eq $path -and (Split-Path -Path $path -Leaf) -eq $leaf){
      if($written -and (Resolve-Path -LiteralPath $file).ProviderPath -eq $file){[IO.File]::Delete($file)}
      [IO.Directory]::Delete($path,$false)
    }
   }
  }
  [pscustomobject]@{Directory=$dir;Label=[DshWorkspaceReadOnly]::Label($dir);DaclProtected=$acl.AreAccessRulesProtected;DirectorySids=($rules.IdentityReference.Value -join ',');MatchingCreateDirectoryAllow=($canCreate.Count -gt 0);Probe=$result} | Format-List
 } catch {Write-Warning "$relative : $($_.Exception.Message)"}
}
