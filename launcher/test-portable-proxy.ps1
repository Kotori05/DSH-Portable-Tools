[CmdletBinding()]
param([Parameter(Mandatory)][string]$NodePath)
$ErrorActionPreference = 'Stop'
$Source = Join-Path (Split-Path -Parent $PSScriptRoot) 'root'
. (Join-Path $Source 'portable-i18n.ps1')
. (Join-Path $Source 'portable-proxy.ps1')
$Node = (Resolve-Path -LiteralPath $NodePath).ProviderPath
$Npm = Join-Path (Split-Path -Parent $Node) 'node_modules\npm\bin\npm-cli.js'
$Previous = @{}
$OriginalWebProxy = [Net.WebRequest]::DefaultWebProxy

function Assert-ProxyTest([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading.Tasks;
public sealed class LocalProxyProbe : IDisposable {
    private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    public Task<string> Request { get; private set; }
    public string Address { get { return "http://" + listener.LocalEndpoint.ToString(); } }
    public LocalProxyProbe(string body) {
        listener.Start();
        Request = Listen(body);
    }
    private async Task<string> Listen(string body) {
        using (TcpClient client = await listener.AcceptTcpClientAsync().ConfigureAwait(false)) {
            var stream = client.GetStream();
            using (var reader = new StreamReader(stream, Encoding.ASCII)) {
                string first = await reader.ReadLineAsync().ConfigureAwait(false);
                string header;
                do { header = await reader.ReadLineAsync().ConfigureAwait(false); }
                while (!String.IsNullOrEmpty(header));
                byte[] response = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: " + body.Length + "\r\n\r\n" + body);
                await stream.WriteAsync(response, 0, response.Length).ConfigureAwait(false);
                return first;
            }
        }
    }
    public void Dispose() { listener.Stop(); }
}
'@

try {
    $script:Answers = [Collections.Generic.Queue[string]]::new()
    foreach ($Answer in 'maybe','n','') { $script:Answers.Enqueue($Answer) }
    function Read-Host { $script:Answers.Dequeue() }
    Assert-ProxyTest ((Select-PortableProxyMode 'Direct') -eq 'Direct' -and $script:Answers.Count -eq 3) 'Explicit mode unexpectedly prompted.'
    Assert-ProxyTest ((Select-PortableProxyMode -NonInteractive) -eq 'Configured' -and $script:Answers.Count -eq 3) 'Noninteractive mode unexpectedly prompted.'
    Assert-ProxyTest ((Select-PortableProxyMode) -eq 'Direct' -and $script:Answers.Count -eq 1) 'N did not choose direct mode.'
    Assert-ProxyTest ((Select-PortableProxyMode) -eq 'Configured' -and $script:Answers.Count -eq 0) 'Enter did not choose configured mode.'

    $Proxy = [LocalProxyProbe]::new('configured path')
    $Origin = [LocalProxyProbe]::new('direct path')
    try {
        Set-PortableNetworkEnvironment @{
            NPM_CONFIG_HTTPS_PROXY = $Proxy.Address; PNPM_CONFIG_HTTPS_PROXY = $Proxy.Address
            NPM_CONFIG_PROXY = $null; PNPM_CONFIG_PROXY = $null; NO_PROXY = $null; NPM_CONFIG_NOPROXY = $null
            HTTPS_PROXY = $Proxy.Address; HTTP_PROXY = $Proxy.Address; ALL_PROXY = $Proxy.Address
            GIT_CONFIG_PARAMETERS = "'http.proxy=$($Proxy.Address)'"
        } $Previous
        $Configured = Get-PortableProxySettings 'Configured'
        $Response = Invoke-PortableWebRequest $Configured 'http://proxy-probe.invalid/asset' 5
        Assert-ProxyTest ($Response.Content -eq 'configured path' -and $Proxy.Request.Result -like 'GET http://proxy-probe.invalid/asset *') 'Configured download did not use the explicit proxy.'
        $Direct = Get-PortableProxySettings 'Direct'
        [Net.WebRequest]::DefaultWebProxy = [Net.WebProxy]::new($Proxy.Address)
        $Response = Invoke-PortableWebRequest $Direct ($Origin.Address + '/asset') 5
        Assert-ProxyTest ($Response.Content -eq 'direct path' -and $Origin.Request.Result -like 'GET /asset *') 'Direct download used the configured proxy.'
        Assert-ProxyTest ([Net.WebRequest]::DefaultWebProxy.Address.AbsoluteUri -eq ($Proxy.Address + '/')) 'The temporary web proxy was not restored.'

        $DirectPrevious = @{}
        try {
            Set-PortableProxyEnvironment $Direct $DirectPrevious
            Assert-ProxyTest (!$env:HTTPS_PROXY -and !$env:HTTP_PROXY -and !$env:ALL_PROXY -and $env:NO_PROXY -eq '*') 'Direct child process variables were not applied.'
            Assert-ProxyTest ($env:GIT_CONFIG_PARAMETERS.EndsWith("'http.proxy='")) 'Direct mode did not override the configured Git proxy.'
            $NpmProxy = (& $Node $Npm config get https-proxy | Out-String).Trim()
            Assert-ProxyTest ($LASTEXITCODE -eq 0 -and $NpmProxy -eq 'null') 'npm did not clear its configured HTTPS proxy.'
        } finally { Restore-PortableNetworkEnvironment $DirectPrevious }
        Assert-ProxyTest ($env:HTTPS_PROXY -eq $Proxy.Address -and $env:NPM_CONFIG_HTTPS_PROXY -eq $Proxy.Address) 'The parent environment was not restored.'

        Set-PortableNetworkEnvironment @{ HTTPS_PROXY = $null; NO_PROXY = $null } $Previous
        $Windows = [pscustomobject]@{ Mode = 'Configured'; Explicit = $null; SystemProxy = [Net.WebProxy]::new($Proxy.Address); Bypass = '' }
        $Windows.SystemProxy.BypassList = @('^https://codeload\.github\.com$')
        $WindowsPrevious = @{}
        try {
            Set-PortableProxyEnvironment $Windows $WindowsPrevious
            Assert-ProxyTest ($env:HTTPS_PROXY -eq ($Proxy.Address + '/') -and ($env:NO_PROXY -split ',') -contains 'codeload.github.com') 'Windows route or bypass did not reach package tools.'
        } finally { Restore-PortableNetworkEnvironment $WindowsPrevious }
    } finally { $Origin.Dispose(); $Proxy.Dispose() }
    Write-Host 'Proxy prompt, configured and direct HTTP requests, npm/Git settings, Windows routing, and environment restoration passed.'
} finally {
    [Net.WebRequest]::DefaultWebProxy = $OriginalWebProxy
    Restore-PortableNetworkEnvironment $Previous
}
