#Requires -Version 5.1
<#
.SYNOPSIS
    VeeamScope - Backup Infrastructure Intelligence
    Runs a local web server on http://localhost:8088 that proxies
    requests to VBR REST API (bypassing CORS and self-signed cert issues).

.USAGE
    Right-click > Run with PowerShell   (or in PS console: .\VeeamHealthCheck.ps1)
    Then open:  http://localhost:8088
#>

param(
    [int]$ListenPort = 8088,
    # Walk every NAS share file by file to count files and folders. This can take a long time on
    # large shares; without it the share size is taken from the latest backup task in VBR.
    [switch]$BrowseNasShares
)

# REST API revision sent in the x-api-version header of every request
$script:ApiVersion = '1.3-rev2'

# ── SSL bypass — works on both PS 5.1 (.NET Framework) and PS 7+ (.NET Core) ──
$vbrHttpSource = @"
using System;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;

public class VbrHttp {
    private static readonly HttpClient _client;

    static VbrHttp() {
        var handler = new HttpClientHandler();
        handler.ServerCertificateCustomValidationCallback =
            (HttpRequestMessage msg, X509Certificate2 cert, X509Chain chain, SslPolicyErrors errors) => true;
        _client = new HttpClient(handler);
        _client.Timeout = TimeSpan.FromSeconds(60);
    }

    public static string Post(string url, string body, string contentType, string apiVersion) {
        var req = new HttpRequestMessage(HttpMethod.Post, url);
        req.Content = new StringContent(body, System.Text.Encoding.UTF8, contentType);
        req.Headers.TryAddWithoutValidation("x-api-version", apiVersion);
        var resp = _client.SendAsync(req).Result;
        return resp.Content.ReadAsStringAsync().Result;
    }

    public static string Get(string url, string token, string apiVersion) {
        var req = new HttpRequestMessage(HttpMethod.Get, url);
        req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
        req.Headers.TryAddWithoutValidation("x-api-version", apiVersion);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        var resp = _client.SendAsync(req).Result;
        resp.EnsureSuccessStatusCode();
        return resp.Content.ReadAsStringAsync().Result;
    }

    public static string PostApi(string url, string body, string token, string apiVersion) {
        var req = new HttpRequestMessage(HttpMethod.Post, url);
        req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
        req.Headers.TryAddWithoutValidation("x-api-version", apiVersion);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        if (!String.IsNullOrEmpty(body))
            req.Content = new StringContent(body, System.Text.Encoding.UTF8, "application/json");
        var resp = _client.SendAsync(req).Result;
        resp.EnsureSuccessStatusCode();
        return resp.Content.ReadAsStringAsync().Result;
    }
}
"@
if (-not ('VbrHttp' -as [type])) {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    try {
        Add-Type -TypeDefinition $vbrHttpSource -ErrorAction Stop
    } catch {
        # Windows PowerShell 5.1 (.NET Framework) does not reference System.Net.Http by default.
        Add-Type -AssemblyName System.Net.Http
        Add-Type -TypeDefinition $vbrHttpSource -ReferencedAssemblies ([System.Net.Http.HttpClient].Assembly.Location)
    }
}

# ── HTML Dashboard (embedded) ────────────────────────────────────────────────
$HTML = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>VeeamScope — Backup Infrastructure Intelligence</title>
<style>
  @import url('https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800&family=JetBrains+Mono:wght@400;600;700&display=swap');
  :root {
    --bg:#0a0e14;--surface:#111720;--surface2:#161e2a;--border:#1e2d3d;
    --green:#00d4aa;--green-dim:#00d4aa22;--blue:#4fc3f7;--orange:#ffb74d;
    --red:#ef5350;--text:#c9d1d9;--text-dim:#8494a3;--white:#e8edf2;
  }
  body.light {
    --bg:#f0f4f8;--surface:#ffffff;--surface2:#e8edf3;--border:#c8d3de;
    --green:#007a63;--green-dim:#007a6320;--blue:#1767b5;--orange:#a85c00;
    --red:#c62828;--text:#1a2636;--text-dim:#5a6a7a;--white:#0d1b2a;
  }
  *{box-sizing:border-box;margin:0;padding:0}
  body{background:var(--bg);color:var(--text);font-family:'JetBrains Mono',monospace;font-size:13px;min-height:100vh;transition:background .25s,color .25s}
  .topbar,.sidebar,.card,.tbl-wrap,.tbl-title,.kv-row,.raw-panel,.f-input,.status-dot,.nav-item{transition:background .25s,color .25s,border-color .25s}
  .topbar{background:var(--surface);border-bottom:1px solid var(--border);padding:16px 24px;display:flex;align-items:center;gap:16px;flex-wrap:wrap}
  .logo{display:flex;align-items:center;gap:7px;font-family:'Inter',sans-serif;font-size:18px;font-weight:800;color:var(--green);letter-spacing:-.5px;white-space:nowrap}
  .logo .brand-mark{width:23px;height:23px;display:block;color:var(--green);flex:0 0 23px}
  .logo .logo-name{color:var(--green);font-weight:800}
  .app-footer{padding:12px 24px 18px;text-align:center;color:var(--text-dim);font:11px 'Inter',sans-serif;border-top:1px solid var(--border)}
  .app-footer a{color:var(--green);text-decoration:none;font-weight:600}
  .app-footer a:hover{text-decoration:underline}
  .about-panel{margin:0 24px 22px;padding:16px 18px;background:var(--surface);border:1px solid var(--border);border-radius:8px}
  .about-heading{color:var(--white);font:700 13px 'Inter',sans-serif;letter-spacing:.04em;text-transform:uppercase;margin-bottom:13px}
  .about-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:12px 22px}
  .about-item{display:flex;flex-direction:column;gap:4px;min-width:0}
  .about-label{color:var(--text-dim);font:500 10px 'Inter',sans-serif;text-transform:uppercase;letter-spacing:.06em}
  .about-value{color:var(--text);font:600 12px 'Inter',sans-serif;overflow-wrap:anywhere}
  .about-link a{color:var(--green);text-decoration:none}
  .about-link a:hover{text-decoration:underline}
  .readme{color:var(--text);font:400 12px/1.65 'Inter',sans-serif;max-width:980px}
  .readme p{margin:0 0 10px}
  .readme h4{margin:14px 0 6px;color:var(--white);font:700 12px 'Inter',sans-serif}
  .readme ul{margin:0 0 6px 18px;padding:0}
  .readme li{margin:3px 0}
  .readme code{font-family:'JetBrains Mono',Consolas,monospace;font-size:11px;background:var(--surface2);border:1px solid var(--border);border-radius:4px;padding:1px 5px;color:var(--text)}
  @media(max-width:600px){.about-panel{margin-left:12px;margin-right:12px}}
  .ab{font-family:'Inter','Segoe UI',system-ui,sans-serif;max-width:1240px}
  .ab-hero{display:flex;gap:24px;align-items:center;flex-wrap:wrap;background:linear-gradient(135deg,var(--surface) 0%,var(--surface2) 100%);border:1px solid var(--border);border-radius:10px;padding:22px 24px}
  .ab-hero h1{font-size:26px;color:var(--white);font-weight:800;letter-spacing:-.3px;margin:0}.ab-hero h1 span{color:var(--green)}
  .ab-ver{display:inline-block;margin-left:10px;font:600 11px 'JetBrains Mono',Consolas,monospace;color:var(--blue);background:color-mix(in srgb,var(--blue) 12%,transparent);border:1px solid var(--blue);border-radius:20px;padding:2px 9px;vertical-align:middle}
  .ab-hero p{color:var(--text-dim);margin:8px 0 0;font-size:13.5px;max-width:560px;line-height:1.55}
  .ab-ro{margin-left:auto;display:flex;align-items:center;gap:14px;border:2px solid var(--green);background:var(--green-dim);border-radius:10px;padding:14px 18px;flex:0 1 420px;min-width:280px;color:var(--green)}
  .ab-ro svg{flex:none}.ab-ro b{display:block;font-size:20px;font-weight:900;color:var(--green);letter-spacing:.5px;text-transform:uppercase}
  .ab-ro small{display:block;color:var(--text);font-size:12px;margin-top:2px;line-height:1.45}.ab-ro small strong{color:var(--white)}
  .ab-info{display:grid;grid-template-columns:repeat(4,1fr);margin-top:16px;background:var(--surface);border:1px solid var(--border);border-radius:8px;overflow:hidden}
  .ab-info>div{padding:14px 18px;border-right:1px solid var(--border);display:flex;gap:12px;align-items:center;min-width:0}.ab-info>div:last-child{border-right:0}
  .ab-lbl{display:block;font-size:10px;text-transform:uppercase;letter-spacing:.8px;color:var(--text-dim);font-weight:700}
  .ab-info .ab-v{display:block;font-size:15px;font-weight:700;color:var(--white);margin-top:2px}.ab-info a.ab-v{color:var(--blue);text-decoration:none;font-size:14px}.ab-info a.ab-v:hover{text-decoration:underline}
  .ab-av{width:38px;height:38px;border-radius:50%;background:var(--green);color:#04120f;display:grid;place-items:center;font-weight:800;font-size:14px;flex:none}body.light .ab-av{color:#fff}
  .ab-li{width:38px;height:38px;border-radius:8px;background:#0a66c2;color:#fff;display:grid;place-items:center;font-weight:800;font-size:16px;flex:none}
  .ab-g3{display:grid;grid-template-columns:repeat(3,1fr);gap:14px;margin-top:16px}
  .ab-g2{display:grid;grid-template-columns:1.15fr 1fr;gap:14px;margin-top:14px}
  .ab-card{background:var(--surface);border:1px solid var(--border);border-radius:8px;padding:16px 18px;min-width:0}
  .ab-card h3{font-size:13px;color:var(--white);display:flex;align-items:center;gap:9px;margin:0 0 8px;font-weight:700}
  .ab-ic{width:28px;height:28px;border-radius:7px;display:grid;place-items:center;background:var(--green-dim);color:var(--green);flex:none}
  .ab-ic.b{background:color-mix(in srgb,var(--blue) 12%,transparent);color:var(--blue)}
  .ab-card p,.ab-card li{color:var(--text);font-size:12.5px;line-height:1.55;margin:0}.ab-card p b,.ab-card li b{color:var(--white)}
  .ab-muted{color:var(--text-dim)!important}
  .ab-no{display:flex;flex-wrap:wrap;gap:6px;margin-top:10px}
  .ab-no span{font-size:11px;font-weight:600;color:var(--text-dim);border:1px solid var(--border);border-radius:4px;padding:2px 7px;text-decoration:line-through;text-decoration-color:var(--red)}
  .ab-req{display:grid;grid-template-columns:repeat(2,1fr);gap:10px;margin-top:4px}
  .ab-ri{background:var(--surface2);border:1px solid var(--border);border-radius:6px;padding:10px 12px}.ab-ri.key{border-color:var(--blue)}
  .ab-ri .ab-rv{font-size:14px;font-weight:700;color:var(--white);margin-top:3px}.ab-ri small{color:var(--text-dim);font-size:11px}
  .ab code{white-space:nowrap;font:11.5px 'JetBrains Mono',Consolas,monospace;background:var(--surface2);border:1px solid var(--border);border-radius:4px;padding:1px 6px;color:var(--text)}
  .ab ol{padding-left:18px;margin:0}.ab ol li{margin:5px 0}
  .ab-tbl{width:100%;border-collapse:collapse;margin-top:10px}
  .ab-tbl th{text-align:left;font-size:10px;text-transform:uppercase;letter-spacing:.8px;color:var(--text-dim);padding:6px 8px;border-bottom:1px solid var(--border);background:transparent;cursor:default}
  .ab-tbl td{padding:8px;border-bottom:1px solid var(--border);font-size:12.5px;vertical-align:top;font-family:'Inter',sans-serif}
  .ab-logs{display:flex;align-items:center;gap:16px}
  .ab-btn{background:var(--green);color:#04120f;border:0;font:700 13px 'Inter',sans-serif;padding:10px 18px;border-radius:6px;display:flex;gap:8px;align-items:center;white-space:nowrap;cursor:pointer}
  .ab-btn:hover{filter:brightness(1.08)}body.light .ab-btn{color:#fff}
  @media(max-width:1100px){.ab-info{grid-template-columns:repeat(2,1fr)}.ab-info>div:nth-child(2){border-right:0}.ab-info>div:nth-child(-n+2){border-bottom:1px solid var(--border)}.ab-g3,.ab-g2{grid-template-columns:1fr}.ab-ro{margin-left:0}}
  @media(max-width:600px){.ab-info,.ab-req{grid-template-columns:1fr}.ab-info>div{border-right:0;border-bottom:1px solid var(--border)}.ab-logs{flex-direction:column;align-items:flex-start}}
  .creds{display:flex;gap:8px;flex:1;flex-wrap:wrap;align-items:center}
  .creds input{background:var(--bg);border:1px solid var(--border);color:var(--text);font-family:'JetBrains Mono',monospace;font-size:12px;padding:7px 10px;border-radius:4px;outline:none;transition:border-color .2s}
  .creds input:focus{border-color:var(--green)}
  .creds input::placeholder{color:var(--text-dim)}
  #inp-host{width:160px}#inp-port{width:72px}#inp-user{width:120px}#inp-pass{width:120px}
  .btn{background:var(--green);color:#000;border:none;font-family:'Inter',sans-serif;font-weight:700;font-size:13px;padding:8px 18px;border-radius:4px;cursor:pointer;white-space:nowrap;transition:opacity .2s,transform .1s}
  .btn:hover{opacity:.85}.btn:active{transform:scale(.97)}.btn:disabled{opacity:.4;cursor:not-allowed}
  .btn-dim{background:var(--surface2);color:var(--text-dim);border:1px solid var(--border);font-family:'Inter',sans-serif;font-weight:600;font-size:12px;padding:7px 12px;border-radius:4px;cursor:pointer}
  .btn-dim:hover{color:var(--white);border-color:var(--text-dim)}
  #status-bar{background:var(--surface2);border-bottom:1px solid var(--border);padding:8px 24px;font-size:11px;color:var(--text-dim);display:flex;align-items:center;gap:10px;min-height:34px}
  .status-dot{width:8px;height:8px;border-radius:50%;background:var(--text-dim);flex-shrink:0;transition:background .3s}
  .status-dot.ok{background:var(--green);box-shadow:0 0 8px var(--green)}
  .status-dot.err{background:var(--red)}.status-dot.busy{background:var(--orange);animation:pulse 1s infinite}
  @keyframes pulse{0%,100%{opacity:1}50%{opacity:.4}}
  .layout{display:flex;height:calc(100vh - 100px)}
  .sidebar{width:220px;flex-shrink:0;background:var(--surface);border-right:1px solid var(--border);overflow-y:auto;padding:12px 0}
  .nav-section{padding:6px 16px 4px;font-size:9px;letter-spacing:1.5px;color:var(--text-dim);text-transform:uppercase}
  .nav-item{display:flex;align-items:center;gap:8px;padding:7px 16px;cursor:pointer;color:var(--text-dim);transition:all .15s;font-size:12px}
  .nav-item:hover{background:var(--surface2);color:var(--white)}
  .nav-item.active{color:var(--green);background:var(--green-dim);border-left:2px solid var(--green);padding-left:14px}
  .nav-item .icon{width:16px;flex:0 0 16px;display:inline-flex;align-items:center;justify-content:center;color:#65b8ff}
  #nav-overview .icon{color:#72b7ff}
  #nav-server .icon{color:#00d4aa}
  #nav-proxies .icon{color:#8ec5ff}
  #nav-repos .icon{color:#c49bff}
  #nav-sobr .icon{color:#55c7e8}
  #nav-managed .icon{color:#91a9c5}
  #nav-wan .icon{color:#39a9bd}
  #nav-tape .icon{color:#a99cf0}
  #nav-workload .icon{color:#62d6c5}
  #nav-jobs .icon{color:#76a9ff}
  #nav-backups .icon{color:#f0bd67}
  #nav-restorepoints .icon{color:#5ed6bd}
  #nav-replication .icon{color:#65c8e8}
  #nav-sessions .icon{color:#b69aff}
  #nav-configsecurity .icon{color:#8ba7d8}
  #nav-security .icon{color:#ff7777}
  #nav-malware .icon{color:#ffad5c}
  #nav-license .icon{color:#f4c95d}
  #nav-debug .icon{color:#9bc9ed}
  #nav-about .icon{color:#65d6b5}
  .nav-item.active .icon{color:var(--green)}
  .nav-badge{margin-left:auto;min-width:23px;text-align:center;background:#263d59;color:#c6e3ff;font-size:10px;font-weight:800;line-height:1.35;padding:2px 7px;border-radius:999px;border:1px solid #365b80;box-shadow:0 1px 4px #0005}
  #badge-jobs{background:#254c78;color:#d9edff;border-color:#3c6d9f}
  #badge-sessions{background:#22566a;color:#d9fbff;border-color:#33849a}
  #badge-security{background:#c93648;color:#fff;border-color:#f06b78}
  /* Light theme navigation contrast overrides; dark theme remains unchanged. */
  body.light .nav-section{color:#42546a}
  body.light .nav-item{color:#26384c}
  body.light .nav-item:hover{color:#10243a;background:#e1e9f1}
  body.light .nav-item.active{color:#005d4d;background:#d8eee8;border-left-color:#007a63}
  body.light .nav-item .icon{filter:none}
  body.light #nav-overview .icon{color:#1767b5}
  body.light #nav-server .icon{color:#007a63}
  body.light #nav-proxies .icon{color:#1767b5}
  body.light #nav-repos .icon{color:#7540a8}
  body.light #nav-sobr .icon{color:#007d9c}
  body.light #nav-managed .icon{color:#405f83}
  body.light #nav-wan .icon{color:#007d9c}
  body.light #nav-tape .icon{color:#5a4a9e}
  body.light #nav-workload .icon{color:#007d70}
  body.light #nav-jobs .icon{color:#1767b5}
  body.light #nav-backups .icon{color:#9a5a00}
  body.light #nav-restorepoints .icon{color:#007d62}
  body.light #nav-replication .icon{color:#007b9b}
  body.light #nav-sessions .icon{color:#6842a0}
  body.light #nav-configsecurity .icon{color:#405f9a}
  body.light #nav-security .icon{color:#c52235}
  body.light #nav-malware .icon{color:#b85a00}
  body.light #nav-license .icon{color:#916000}
  body.light #nav-debug .icon{color:#315f86}
  body.light #nav-about .icon{color:#007d62}
  body.light .nav-item.active .icon{color:#006c58}
  body.light .nav-badge{box-shadow:0 1px 4px #20364b55}
  .main{flex:1;overflow-y:auto;padding:24px;background:var(--bg)}
  .section{display:none}.section.active{display:block}
  .section-header{display:flex;align-items:baseline;gap:12px;margin-bottom:20px;padding-bottom:12px;border-bottom:1px solid var(--border)}
  .section-title{font-family:'Inter',sans-serif;font-size:22px;font-weight:800;color:var(--white)}
  .section-sub{font-size:11px;color:var(--text-dim)}
  .card-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(190px,1fr));gap:12px;margin-bottom:20px}
  .card{background:var(--surface);border:1px solid var(--border);border-radius:6px;padding:14px 16px}
  .hs-banner{display:flex;gap:22px;align-items:center;background:var(--surface);border:1px solid var(--border);border-left:4px solid var(--green);border-radius:8px;padding:16px 20px;margin-bottom:16px;font-family:'Inter',sans-serif}
  .hs-banner.hs-warn{border-left-color:var(--orange)}.hs-banner.hs-bad{border-left-color:var(--red)}
  .hs-num{font-size:40px;font-weight:800;line-height:1.05;color:var(--white)}.hs-num small{font-size:14px;color:var(--text-dim);font-weight:600;margin-left:3px}
  .hs-num.green{color:var(--green)}.hs-num.orange{color:var(--orange)}.hs-num.red{color:var(--red)}
  .hs-body{flex:1;min-width:0}.hs-status{font-size:15px;font-weight:700}.hs-status.green{color:var(--green)}.hs-status.orange{color:var(--orange)}.hs-status.red{color:var(--red)}
  .hs-counts{display:flex;gap:8px;flex-wrap:wrap;margin:6px 0}.hs-c{font-size:11px;font-weight:600;border:1px solid currentColor;border-radius:12px;padding:1px 9px}
  .hs-c.red{color:var(--red)}.hs-c.orange{color:var(--orange)}.hs-c.blue{color:var(--blue)}.hs-c.green{color:var(--green)}
  .hs-risk{font-size:12.5px;color:var(--text);line-height:1.5}.hs-risk b{color:var(--white)}
  @media(max-width:600px){.hs-banner{flex-direction:column;align-items:flex-start}}
  #sess-tbody td:nth-child(4),#sess-tbody td:nth-child(5){white-space:nowrap}
  .hs-findings{margin-bottom:16px}.hs-findings td{vertical-align:top;white-space:normal;font-family:'Inter','Segoe UI',sans-serif;font-size:12px}.hs-findings .hs-c{display:inline-block}.hs-toggle{margin:10px 12px 12px}
  .card-label{font-family:'Inter',sans-serif;font-size:11px;font-weight:600;color:var(--text-dim);text-transform:uppercase;letter-spacing:1px;margin-bottom:6px}
  .card-value{font-family:'Inter',sans-serif;font-size:26px;font-weight:800;color:var(--white)}
  .card-value.green{color:var(--green)}.card-value.orange{color:var(--orange)}.card-value.red{color:var(--red)}
  .card-detail{font-size:10px;color:var(--text-dim);margin-top:4px}
  .tbl-wrap{background:var(--surface);border:1px solid var(--border);border-radius:6px;overflow:hidden;margin-bottom:20px}
  .tbl-title{padding:10px 16px;font-family:'Inter',sans-serif;font-size:13px;font-weight:700;color:var(--white);border-bottom:1px solid var(--border);background:var(--surface2);display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}
  table{width:100%;border-collapse:collapse}
  th{text-align:left;padding:8px 12px;font-size:10px;color:var(--text-dim);text-transform:uppercase;letter-spacing:.8px;border-bottom:1px solid var(--border);background:var(--surface2);white-space:nowrap;cursor:pointer;user-select:none;transition:color .15s}
  th:hover{color:var(--white)}
  th.sort-asc::after{content:' ▲';color:var(--green);font-size:9px}
  th.sort-desc::after{content:' ▼';color:var(--green);font-size:9px}
  th[data-nosort]{cursor:default}
  td{padding:8px 12px;border-bottom:1px solid var(--border);vertical-align:middle;font-size:12px;color:var(--text)}
  tr:last-child td{border-bottom:none}tr:hover td{background:var(--surface2)}
  .badge{display:inline-block;padding:2px 8px;border-radius:3px;font-size:10px;font-weight:600;text-transform:uppercase}
  .badge-success{background:#00d4aa22;color:var(--green);border:1px solid #00d4aa44}
  .badge-warn{background:#ffb74d22;color:var(--orange);border:1px solid #ffb74d44}
  .badge-error{background:#ef535022;color:var(--red);border:1px solid #ef535044}
  .badge-info{background:#4fc3f722;color:var(--blue);border:1px solid #4fc3f744}
  .tick{color:var(--green);font-weight:700}.cross{color:var(--text-dim);font-weight:700}
  .loading{display:flex;align-items:center;justify-content:center;padding:40px;color:var(--text-dim);gap:10px}
  .spinner{width:16px;height:16px;border:2px solid var(--border);border-top-color:var(--green);border-radius:50%;animation:spin .7s linear infinite}
  @keyframes spin{to{transform:rotate(360deg)}}
  .empty{text-align:center;padding:60px 20px;color:var(--text-dim)}
  .empty-icon{font-size:40px;margin-bottom:12px}
  .empty-title{font-family:'Inter',sans-serif;font-size:16px;color:var(--white);margin-bottom:6px}
  .progress-bar-wrap{background:var(--border);border-radius:3px;height:6px;overflow:hidden;margin-top:6px}
  .progress-bar{height:100%;border-radius:3px;background:var(--green);transition:width .5s}
  .progress-bar.warn{background:var(--orange)}.progress-bar.crit{background:var(--red)}
  .overview-grid{display:grid;grid-template-columns:1fr 1fr;gap:16px;margin-bottom:20px}
  .info-kv{display:flex;flex-direction:column;gap:6px}
  .kv-row{display:flex;justify-content:space-between;align-items:center;padding:6px 12px;background:var(--surface2);border-radius:4px;gap:8px}
  .kv-key{color:var(--text-dim);font-size:11px}.kv-val{color:var(--white);font-weight:600;font-size:12px;text-align:right}
  .result-Success::before{content:'●';color:var(--green);margin-right:5px}
  .result-Warning::before{content:'●';color:var(--orange);margin-right:5px}
  .result-Failed::before{content:'●';color:var(--red);margin-right:5px}
  .result-ActionRequired::before{content:'●';color:var(--orange);margin-right:5px}
  .result-Running::before,.result-Working::before{content:'●';color:var(--blue);margin-right:5px;animation:pulse 1s infinite}
  .result-None::before,.result-unknown::before{content:'●';color:var(--text-dim);margin-right:5px}
  .api-note{background:#ffb74d11;border:1px solid #ffb74d33;border-radius:4px;padding:10px 14px;font-size:11px;color:var(--orange);margin-bottom:16px}
  .api-note strong{color:#ffcc80}
  body.light .api-note{background:#fff4e5;border-color:#f0c48a}body.light .api-note strong{color:#7a4300}
  .raw-toggle,.raw-toggle + .raw-panel{display:none!important}
  .raw-toggle{font-size:11px;color:var(--text-dim);cursor:pointer;text-decoration:underline;display:inline-block;margin-bottom:6px}
  .raw-panel{background:var(--surface2);border:1px solid var(--border);border-radius:4px;padding:12px;font-size:11px;color:var(--text-dim);max-height:300px;overflow-y:auto;white-space:pre-wrap;word-break:break-all;display:none;margin-bottom:16px}
  .f-input{background:var(--bg);border:1px solid var(--border);color:var(--text);font-family:'JetBrains Mono',monospace;font-size:11px;padding:4px 8px;border-radius:3px;outline:none}
  .f-input:focus{border-color:var(--green)}
  .auto-refresh-wrap{display:flex;align-items:center;gap:4px}
  #btn-auto.active{background:var(--red);color:#fff;border-color:var(--red);font-weight:700}
  .f-btn{background:var(--surface2);border:1px solid var(--border);color:var(--text-dim);font-family:'JetBrains Mono',monospace;font-size:11px;padding:4px 8px;border-radius:3px;cursor:pointer}
  .f-btn:hover{color:var(--white)}
  .check-item{display:flex;align-items:center;gap:12px;padding:9px 12px;border-bottom:1px solid var(--border);font-size:12px}
  .check-item:last-child{border-bottom:none}
  .check-icon{font-size:15px;flex-shrink:0}
  .check-label{flex:1;color:var(--text)}
  .check-result{font-weight:600;font-size:11px}
  .exp-btn{background:none;border:none;color:var(--text-dim);cursor:pointer;font-size:11px;padding:0 4px;line-height:1;border-radius:2px;transition:color .15s;font-family:inherit}
  .exp-btn:hover{color:var(--green)}
  .job-exp-row td{background:var(--surface2)!important}
  ::-webkit-scrollbar{width:6px;height:6px}
  ::-webkit-scrollbar-track{background:var(--bg)}
  ::-webkit-scrollbar-thumb{background:var(--border);border-radius:3px}

.job-config-panel{margin:10px 0 12px;padding:12px;border:1px solid var(--border);border-radius:5px;background:var(--panel)}
.job-config-heading{font-size:11px;font-weight:700;letter-spacing:.5px;color:var(--accent);text-transform:uppercase;margin:2px 0 9px}
.job-config-collapse{display:flex;align-items:center;gap:9px;width:100%;padding:2px 0 8px;border:0;background:transparent;color:var(--accent);font:inherit;font-size:11px;font-weight:700;letter-spacing:.5px;text-transform:uppercase;text-align:left;cursor:pointer}.job-config-collapse:hover{color:var(--green)}.job-config-chevron{display:inline-block;width:12px;flex:0 0 12px;font-size:10px;transition:transform .12s ease}.job-config-collapse[aria-expanded="true"] .job-config-chevron{transform:rotate(90deg)}.job-config-collapse-body[hidden]{display:none}
.job-config-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:7px}
.job-config-object-scope{margin-top:8px}.job-config-object-scope .job-config-collapse{padding:4px 0 7px}.job-config-list{display:flex;flex-direction:column;gap:0;max-width:100%}.job-config-list-row{display:flex;justify-content:flex-start;align-items:flex-start;gap:14px;padding:5px 2px;border-bottom:1px solid var(--border);font-size:11px;line-height:1.5;max-width:100%}.job-config-list-row:last-child{border-bottom:none}.job-config-list-row span{color:var(--text-dim);flex:0 1 auto;min-width:0;max-width:55%;overflow-wrap:anywhere}.job-config-list-row strong{font-weight:600;text-align:left;overflow-wrap:anywhere;flex:0 1 auto;max-width:45%}@media(max-width:700px){.job-config-list-row{gap:9px}.job-config-list-row span{max-width:58%}.job-config-list-row strong{max-width:42%}}
.job-config-item{padding:7px 9px;background:var(--bg);border:1px solid var(--border);border-radius:4px;min-width:0}
.job-config-item span{display:block;color:var(--text-dim);font-size:10px;margin-bottom:4px}
.job-config-item strong{display:block;font-size:11px;font-weight:500;overflow-wrap:anywhere}
.ha-status-compact{margin:8px 0;padding:8px 11px;border:1px solid var(--border);border-radius:7px;background:var(--surface2)}.ha-status-inline{display:flex;align-items:center;justify-content:space-between;gap:12px;font-size:11px;padding:3px 0}.ha-status-inline strong{font-weight:700;color:var(--green)}.ha-detail-inline{font-size:10px;color:var(--text-dim);line-height:1.55;margin-top:3px;overflow-wrap:anywhere}
.job-config-schedule{margin-top:12px;padding-top:9px;border-top:1px solid var(--border);font-size:11px;line-height:1.65;overflow-wrap:anywhere}
.job-config-footnote{margin-top:9px;color:var(--text-dim);font-size:10px}

</style>
</head>
<body>
<div class="topbar">
  <div class="logo" aria-label="VeeamScope">
    <svg class="brand-mark" viewBox="0 0 48 48" aria-hidden="true"><rect x="2" y="2" width="44" height="44" rx="11" fill="currentColor"/><path d="M24 11.5 33 15v7.2c0 6.1-3.6 10.5-9 13.1-5.4-2.6-9-7-9-13.1V15l9-3.5Z" fill="none" stroke="#fff" stroke-width="2.8" stroke-linejoin="round"/><path d="m19.7 23.8 3 3 5.8-6" fill="none" stroke="#fff" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round"/></svg>
    <span class="logo-name">VeeamScope</span>
  </div>
  <div class="creds">
    <input id="inp-host" type="text"     placeholder="VBR IP/hostname">
    <input id="inp-port" type="number"   placeholder="Port" value="9419">
    <input id="inp-user" type="text"     placeholder="Username">
    <input id="inp-pass" type="password" placeholder="Password">
    <button class="btn" id="btn-connect">&#9654; Connect &amp; Pull Data</button>
    <div class="auto-refresh-wrap">
      <button class="btn-dim" id="btn-auto" onclick="toggleAutoRefresh()" title="Toggle auto refresh">&#9654; Auto Refresh OFF</button>
      <select id="sel-interval" class="f-input" onchange="setRefreshInterval()" title="Refresh interval">
        <option value="30">30 min</option>
        <option value="60" selected>1 hour</option>
        <option value="120">2 hours</option>
        <option value="360">6 hours</option>
        <option value="720">12 hours</option>
        <option value="1440">24 hours</option>
      </select>
    </div>
    <button class="btn-dim" id="btn-export-pdf" onclick="printReport()" title="Create the health check report as a PDF file">&#128438; Export PDF Report</button>
    <button class="btn-dim" id="btn-export-html" onclick="exportFullDashboard()" title="Save the complete dashboard as a standalone HTML file">&#8681; Export Full Dashboard</button>
    <button class="btn-dim" id="btn-export-pptx" onclick="exportPowerPoint()" title="Export an editable PowerPoint report">&#128202; Export PowerPoint Report</button>
    <button class="btn-dim" id="btn-theme" onclick="toggleTheme()" title="Toggle light/dark mode">&#9788; Light</button>
  </div>
</div>
<div id="status-bar">
  <div class="status-dot" id="dot"></div>
  <span id="status-msg">Enter VBR credentials and click Connect. (Proxy running locally — no CORS issues)</span>
</div>
<div class="layout">
  <nav class="sidebar">
    <div class="nav-section">Dashboard</div>
    <div class="nav-item active" onclick="showSection('overview')" id="nav-overview"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/></svg></span> Overview</div>
    <div class="nav-section">Infrastructure</div>
    <div class="nav-item" onclick="showSection('server')"  id="nav-server"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="4" width="18" height="7" rx="1.5"/><rect x="3" y="13" width="18" height="7" rx="1.5"/><path d="M7 7.5h.01M7 16.5h.01"/></svg></span> Backup Server</div>
    <div class="nav-item" onclick="showSection('proxies')" id="nav-proxies"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 8h15l-3-3M20 16H5l3 3"/></svg></span> Proxies</div>
    <div class="nav-item" onclick="showSection('repos')"   id="nav-repos"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14c0 1.7 3.6 3 8 3s8-1.3 8-3V5M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3"/></svg></span> Repositories</div>
    <div class="nav-item" onclick="showSection('sobr')"    id="nav-sobr"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 19h10a4.5 4.5 0 0 0 .6-9A6 6 0 0 0 6 10.5 4.3 4.3 0 0 0 7 19z"/></svg></span> SOBRs</div>
    <div class="nav-item" onclick="showSection('managed')" id="nav-managed"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="4" width="18" height="12" rx="1.5"/><path d="M8 20h8M12 16v4"/></svg></span> Managed Servers</div>
    <div class="nav-item" onclick="showSection('wan')" id="nav-wan" style="display:none"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M13 2L4 14h7l-1 8 9-12h-7z"/></svg></span> WAN Accelerators</div>

    <div class="nav-section">Workload</div>
    <div class="nav-item" onclick="showSection('workload')" id="nav-workload"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3l9 5-9 5-9-5z"/><path d="M3 13l9 5 9-5"/></svg></span> Workload Summary</div>
    <div class="nav-section">Protection</div>
    <div class="nav-item" onclick="showSection('jobs')"     id="nav-jobs"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 4l13 8-13 8z"/></svg></span> Jobs <span class="nav-badge" id="badge-jobs"></span></div>
    <div class="nav-item" onclick="showSection('backups')" id="nav-backups"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="4" width="18" height="5" rx="1"/><path d="M5 9v11h14V9M10 13h4"/></svg></span> Backup Inventory</div>
    <div class="nav-item" onclick="showSection('restorepoints')" id="nav-restorepoints"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5"/><path d="M12 7v5l3 2"/></svg></span> Restore Point Health</div>
    <div class="nav-item" onclick="showSection('replication')" id="nav-replication"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="8" y="8" width="12" height="12" rx="1.5"/><path d="M16 8V5a1 1 0 0 0-1-1H5a1 1 0 0 0-1 1v10a1 1 0 0 0 1 1h3"/></svg></span> Replication</div>
    <div class="nav-item" onclick="showSection('sessions')" id="nav-sessions"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 6h12M9 12h12M9 18h12M4 6h.01M4 12h.01M4 18h.01"/></svg></span> Sessions <span class="nav-badge" id="badge-sessions"></span></div>
    <div class="nav-section">Security &amp; Configuration</div>
    <div class="nav-item" onclick="showSection('configsecurity')" id="nav-configsecurity"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 6h9M17 6h3M4 12h3M11 12h9M4 18h11M19 18h1"/><circle cx="15" cy="6" r="2"/><circle cx="9" cy="12" r="2"/><circle cx="17" cy="18" r="2"/></svg></span> Configuration &amp; Security</div>
    <div class="nav-item" onclick="showSection('security')" id="nav-security"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 2l8 3v6c0 5-3.5 9.5-8 11-4.5-1.5-8-6-8-11V5z"/><path d="M9 12l2 2 4-4"/></svg></span> Security <span class="nav-badge" id="badge-security"></span></div>
    <div class="nav-item" onclick="showSection('malware')"  id="nav-malware"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3L2 20h20z"/><path d="M12 10v4M12 17h.01"/></svg></span> Malware</div>
    <div class="nav-section">Licensing</div>
    <div class="nav-item" onclick="showSection('license')" id="nav-license"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="8" cy="15" r="4"/><path d="M11 12l9-9M16 7l3 3"/></svg></span> License</div>
    <div class="nav-section">Help</div>
    <div class="nav-item" onclick="showSection('about')" id="nav-about"><span class="icon"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5h.01"/></svg></span> About</div>
  </nav>
  <main class="main">
    <div class="section active" id="sec-overview">
      <div class="section-header"><div class="section-title">Overview</div><div class="section-sub">Health Check Summary</div></div>
      <div id="overview-body"><div class="empty"><div class="empty-icon">&#8862;</div><div class="empty-title">Not connected</div><div>Enter credentials above and click Connect.</div></div></div>
    </div>
    <div class="section" id="sec-server">
      <div class="section-header"><div class="section-title">Backup Server</div><div class="section-sub">Version, database, time and configuration backup</div></div>
      <div id="server-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-proxies">
      <div class="section-header"><div class="section-title">Proxy Info</div><div class="section-sub">Backup proxies and task slots</div></div>
      <div id="proxies-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-repos">
      <div class="section-header"><div class="section-title">Repository Info</div><div class="section-sub">Backup repositories, capacity and immutability</div></div>
      <div id="repos-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-sobr">
      <div class="section-header"><div class="section-title">Scale-Out Backup Repositories</div><div class="section-sub">Performance, capacity and archive tiers</div></div>
      <div id="sobr-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-managed">
      <div class="section-header"><div class="section-title">Managed Servers</div><div class="section-sub">Servers and hypervisors managed by VBR</div></div>
      <div id="managed-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-wan">
      <div class="section-header"><div class="section-title">WAN Accelerator Info</div><div class="section-sub">WAN accelerators and cache</div></div>
      <div id="wan-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-workload">
      <div class="section-header"><div class="section-title">Workload Summary</div><div class="section-sub">Protected objects by platform + infrastructure inventory</div></div>
      <div id="workload-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-jobs">
      <div class="section-header"><div class="section-title">Job Info</div><div class="section-sub">Backup, copy and replication jobs</div></div>
      <div id="jobs-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-sessions">
      <div class="section-header"><div class="section-title">Job Sessions</div><div class="section-sub">Most recent job and system sessions</div></div>
      <div id="sessions-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-backups">
      <div class="section-header"><div class="section-title">Backup Inventory</div><div class="section-sub">REST backup inventory, platform and repository relationships</div></div>
      <div id="backups-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-restorepoints">
      <div class="section-header"><div class="section-title">Restore Point Health</div><div class="section-sub">Restore-point age, coverage and malware status</div></div>
      <div id="restorepoints-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-replication">
      <div class="section-header"><div class="section-title">Replication</div><div class="section-sub">Replica inventory and latest replica recovery points</div></div>
      <div id="replication-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-tape">
      <div class="section-header"><div class="section-title">Tape Infrastructure</div><div class="section-sub">Tape operations visibility via VBR REST API</div></div>
      <div id="tape-body">
        <div class="tbl-wrap">
          <div class="tbl-title">Tape API Availability</div>
          <div class="empty" style="padding:22px 16px">
            <div class="empty-icon">&#128190;</div>
            <div class="empty-title">Tape operations are not exposed by the VBR REST API</div>
            <div style="max-width:760px;margin:8px auto 0;line-height:1.7">
              The Veeam Backup &amp; Replication REST API version used by VeeamScope does not currently provide dedicated endpoints for tape infrastructure and tape operations. Therefore, this section cannot report tape libraries, drives, media pools, tape jobs, media inventory or tape operation history.
              <br><br>
              <strong>Data collection status:</strong> Not available through the supported VBR REST API. No PowerShell cmdlets, direct database queries or undocumented interfaces are used as a workaround.
              <br><br>
              This section is reserved for future VBR REST API support. It will be updated when the required endpoints become available.
            </div>
          </div>
        </div>
      </div>
    </div>
    <div class="section" id="sec-configsecurity">
      <div class="section-header"><div class="section-title">Configuration &amp; Security</div><div class="section-sub">Global exclusions, credential metadata, encryption indicators and VBR options</div></div>
      <div id="configsecurity-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-security">
      <div class="section-header"><div class="section-title">Security Summary</div><div class="section-sub">Security &amp; Compliance Analyzer results</div></div>
      <div id="security-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-malware">
      <div class="section-header"><div class="section-title">Malware Detection</div><div class="section-sub">Malware detection events and settings</div></div>
      <div id="malware-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-license">
      <div class="section-header"><div class="section-title">License Info</div><div class="section-sub">License, instances and expiry</div></div>
      <div id="license-body"><div class="loading"><div class="spinner"></div> Waiting&hellip;</div></div>
    </div>
    <div class="section" id="sec-debug">
      <div class="section-header"><div><div class="section-title">Raw API Data</div><div class="section-sub">Full JSON response from all endpoints</div></div><button class="btn-dim" id="btn-export-raw-api" onclick="exportRawApiData()" title="Export all collected API responses as a text file">&#8681; Export Raw API Data (.txt)</button></div>
      <div id="debug-body"><div class="empty"><div class="empty-title">Connect first to see raw data</div></div></div>
    </div>
    <div class="section" id="sec-about">
      <div class="section-header"><div class="section-title">About VeeamScope</div><div class="section-sub">Tool information, requirements and support</div></div>
      <div class="ab">
        <div class="ab-hero">
          <div><h1>Veeam<span>Scope</span><span class="ab-ver">Rev66</span></h1>
          <p>Health check and reporting for Veeam Backup &amp; Replication. Reads your VBR server, shows a live dashboard, and exports PDF, PowerPoint and offline HTML reports.</p></div>
          <div class="ab-ro">
            <svg width="42" height="42" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M12 2l8 3v6c0 5-3.5 9.5-8 11-4.5-1.5-8-6-8-11V5l8-3z"/><path d="M8.5 12l2.5 2.5 4.5-5"/></svg>
            <div><b>Read only</b><small>VeeamScope only reads data. It makes <strong>no changes</strong> to your VBR server, jobs, settings or backups.</small></div>
          </div>
        </div>
        <div class="ab-info">
          <div><span class="ab-av">MH</span><div><span class="ab-lbl">Developed by</span><span class="ab-v">Moro Hekim</span></div></div>
          <div><span class="ab-ic b"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><path d="M20 12l-8 8-9-9V3h8z"/><circle cx="7.5" cy="7.5" r="1.5"/></svg></span><div><span class="ab-lbl">Current version</span><span class="ab-v">Rev66</span></div></div>
          <div><span class="ab-ic b"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><rect x="3" y="5" width="18" height="16" rx="2"/><path d="M3 10h18M8 3v4M16 3v4"/></svg></span><div><span class="ab-lbl">Release date</span><span class="ab-v">30 November 2026</span></div></div>
          <div><span class="ab-li">in</span><div><span class="ab-lbl">LinkedIn</span><a class="ab-v" href="https://www.linkedin.com/in/moro-hekim-b8664117/" target="_blank" rel="noopener noreferrer">View profile &#8599;</a></div></div>
        </div>
        <div class="ab-g3">
          <div class="ab-card"><h3><span class="ab-ic"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M8 12h8"/></svg></span>No changes, ever</h3>
            <p>Only <b>GET</b> requests and read-only inventory queries. Nothing is created, edited, started, stopped or deleted.</p></div>
          <div class="ab-card"><h3><span class="ab-ic"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><path d="M4 7h16M4 12h16M4 17h10"/></svg></span>VBR REST API only</h3>
            <p>Connects over <b>HTTPS</b> to the VBR REST API (port 9419). No other connection method is used.</p>
            <div class="ab-no" title="Not used by VeeamScope"><span>SSH</span><span>Telnet</span><span>WinRM</span><span>PS Remoting</span><span>WMI</span><span>Agents</span></div></div>
          <div class="ab-card"><h3><span class="ab-ic"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 018 0v4"/></svg></span>Credentials never stored</h3>
            <p>Used in memory for this session only, never written to disk. Reports show counts, never user names or passwords. Dashboard runs on <b>localhost</b> only.</p></div>
        </div>
        <div class="ab-g2">
          <div class="ab-card"><h3><span class="ab-ic b"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><path d="M9 11l3 3 8-8"/><path d="M20 12v7a2 2 0 01-2 2H6a2 2 0 01-2-2V5a2 2 0 012-2h9"/></svg></span>Requirements</h3>
            <div class="ab-req">
              <div class="ab-ri key"><span class="ab-lbl">Required VBR version</span><div class="ab-rv">13.1 or later</div><small>Tested on 13.1.2.57</small></div>
              <div class="ab-ri key"><span class="ab-lbl">Required REST API</span><div class="ab-rv">1.3-rev2</div><small>Included with VBR 13.1+</small></div>
              <div class="ab-ri"><span class="ab-lbl">Network</span><div class="ab-rv">Port 9419</div><small>VBR REST API, reachable from this PC</small></div>
              <div class="ab-ri"><span class="ab-lbl">PowerShell</span><div class="ab-rv">5.1 or 7</div><small>Windows PowerShell or PowerShell 7</small></div>
              <div class="ab-ri"><span class="ab-lbl">Account</span><div class="ab-rv">Read-only user</div><small>Some security data needs Backup Administrator</small></div>
              <div class="ab-ri"><span class="ab-lbl">PDF export</span><div class="ab-rv">Edge or Chrome</div><small>Otherwise the print dialog opens</small></div>
            </div></div>
          <div class="ab-card"><h3><span class="ab-ic b"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><path d="M5 4l7 8-7 8M13 20h7"/></svg></span>How to run</h3>
            <ol><li>Run <code>.\VeeamScope_rev66.ps1</code> in PowerShell.</li><li>The dashboard opens at <code>http://localhost:8088</code>.</li><li>Enter server, port, user and password, then <b>Connect &amp; Pull Data</b>.</li></ol>
            <table class="ab-tbl"><tr><th>Parameter</th><th>What it does</th></tr>
              <tr><td><code>-ListenPort 8089</code></td><td>Use another local port if 8088 is busy.</td></tr>
              <tr><td><code>-BrowseNasShares</code></td><td>Count files and folders on every NAS share (slow). Default reads sizes from the latest backup.</td></tr></table></div>
        </div>
        <div class="ab-g2">
          <div class="ab-card"><h3><span class="ab-ic b"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><path d="M12 3v12M7 10l5 5 5-5M5 21h14"/></svg></span>Logs for support</h3>
            <div class="ab-logs"><p>Save everything VeeamScope read from the VBR REST API to a text file. Passwords, tokens and keys are removed before saving.</p>
            <button class="ab-btn" id="btn-export-logs" onclick="exportRawApiData()" title="Download all data collected from the VBR REST API as a text file">&#10515; Export Logs</button></div></div>
          <div class="ab-card"><h3><span class="ab-ic b"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 8v5M12 16.5v.5"/></svg></span>Not available from the VBR REST API</h3>
            <p class="ab-muted">Tape infrastructure (libraries, media pools, tape jobs), CDP policies, and CPU / memory of infrastructure servers (proxies show task slots instead). These are shown as <i>Not available</i>. The <b>WAN Accelerators</b> page appears in the menu automatically when WAN accelerators are configured.</p></div>
        </div>
      </div>
    </div>
  </main>
</div>
<footer class="app-footer">VeeamScope · Developed by <a href="https://www.linkedin.com/in/moro-hekim-b8664117/" target="_blank" rel="noopener noreferrer">Moro Hekim</a></footer>
<script>
let DATA = window.__VEEAMSCOPE_EXPORT_DATA__ || {};

function toggleTheme() {
  const light = document.body.classList.toggle('light');
  const btn = document.getElementById('btn-theme');
  if (btn) btn.textContent = light ? '☀ Dark' : '☀ Light';
  try { localStorage.setItem('vhc-theme', light ? 'light' : 'dark'); } catch(e){}
}
(function(){
  try { if (localStorage.getItem('vhc-theme')==='light') {
    document.body.classList.add('light');
    document.addEventListener('DOMContentLoaded', ()=>{ const b=document.getElementById('btn-theme'); if(b) b.textContent='☀ Dark'; });
  }} catch(e){}
})();

// ── Table sorting ────────────────────────────────────────────────────────────
function sortTh(th) {
  if (th.dataset.nosort !== undefined) return;
  const table = th.closest('table');
  if (!table) return;
  const tbody = table.querySelector('tbody');
  if (!tbody) return;
  const col = Array.from(th.parentElement.children).indexOf(th);
  const asc = th.dataset.dir !== 'asc';
  // Clear all headers in this table
  table.querySelectorAll('th').forEach(h => { h.classList.remove('sort-asc','sort-desc'); h.dataset.dir=''; });
  th.dataset.dir = asc ? 'asc' : 'desc';
  th.classList.add(asc ? 'sort-asc' : 'sort-desc');
  const rows = Array.from(tbody.querySelectorAll('tr:not(.job-exp-row)'));
  rows.sort((a, b) => {
    const av = a.cells[col]?.textContent.trim() || '';
    const bv = b.cells[col]?.textContent.trim() || '';
    const an = parseFloat(av.replace(/[^\d.-]/g,''));
    const bn = parseFloat(bv.replace(/[^\d.-]/g,''));
    const numOk = !isNaN(an) && !isNaN(bn) && av !== '' && bv !== '';
    const cmp = numOk ? an - bn : av.localeCompare(bv, undefined, {sensitivity:'base'});
    return asc ? cmp : -cmp;
  });
  rows.forEach(r => tbody.appendChild(r));
}
document.addEventListener('click', e => { const th = e.target.closest('thead th'); if (th) sortTh(th); });

// Gate flag — only authorized callers (user click or timer) may run connect()
window._vhcManualClick = false;
document.getElementById('btn-connect')?.addEventListener('click', e => {  // absent in offline snapshots
  if (!e.isTrusted) return; // block programmatic element.click()
  window._vhcManualClick = true;
  connect();
});

// Store timer on window so stale timers from old page instances can be cleared
if (window._vhcTimer) { clearInterval(window._vhcTimer); window._vhcTimer = null; }
window._vhcAutoOn = false;

function stopAutoRefresh() {
  window._vhcAutoOn = false;
  if (window._vhcTimer) { clearInterval(window._vhcTimer); window._vhcTimer = null; }
  const btn = document.getElementById('btn-auto');
  if (btn) { btn.textContent = '▶ Auto Refresh OFF'; btn.classList.remove('active'); }
}

function startAutoRefresh(fromIntervalChange) {
  // Every refresh reads everything again (30 days of sessions, the VM inventory, all backup
  // objects), so the shortest interval is 30 minutes and the user confirms it once.
  if (!fromIntervalChange && !window._vhcAutoConfirmed) {
    if (!confirm('Auto refresh reads all data from the VBR server again at every interval (30 days of sessions, the full VM inventory and all backup objects). On large servers each refresh can take several minutes and adds load to the VBR server.\n\nTurn on auto refresh?')) return;
    window._vhcAutoConfirmed = true;
  }
  stopAutoRefresh();
  window._vhcAutoOn = true;
  const mins = Math.max(30, parseInt(document.getElementById('sel-interval')?.value || '60', 10));
  const btn  = document.getElementById('btn-auto');
  const durationLabel = mins < 60 ? `${mins} min` : mins % 60 === 0 ? `${mins/60} hour${mins===60?'':'s'}` : `${Math.floor(mins/60)}h ${mins%60}m`;
  if (btn) { btn.textContent = '■ Auto Refresh ON (' + durationLabel + ')'; btn.classList.add('active'); }
  window._vhcTimer = setInterval(() => {
    if (!window._vhcAutoOn) { stopAutoRefresh(); return; }
    const host = document.getElementById('inp-host')?.value.trim();
    const user = document.getElementById('inp-user')?.value.trim();
    if (document.getElementById('btn-connect')?.disabled) return;   // previous refresh still running
    if (host && user) connect();
  }, mins * 60 * 1000);
}

function toggleAutoRefresh() {
  if (window._vhcAutoOn) stopAutoRefresh(); else startAutoRefresh();
}

function setRefreshInterval() {
  if (window._vhcAutoOn) startAutoRefresh(true);
}

function setStatus(state, msg) {
  document.getElementById('dot').className = 'status-dot ' + state;
  document.getElementById('status-msg').textContent = msg;
}

function showSection(name) {
  document.querySelectorAll('.section').forEach(s => s.classList.remove('active'));
  document.querySelectorAll('.nav-item').forEach(n => n.classList.remove('active'));
  document.getElementById('sec-' + name)?.classList.add('active');
  document.getElementById('nav-' + name)?.classList.add('active');
}

async function connect() {
  // Block any caller that isn't the user's button click (window._vhcManualClick)
  // or our own auto-refresh timer (window._vhcAutoOn).
  // This stops browser extensions that call connect() directly by name.
  if (!window._vhcAutoOn && !window._vhcManualClick) return;
  window._vhcManualClick = false; // consume the flag before first await

  const host = document.getElementById('inp-host').value.trim();
  const port = document.getElementById('inp-port').value.trim() || '9419';
  const user = document.getElementById('inp-user').value.trim();
  const pass = document.getElementById('inp-pass').value;
  if (!host || !user || !pass) { setStatus('err', 'Please fill in all fields.'); return; }

  document.getElementById('btn-connect').disabled = true;
  setStatus('busy', 'Connecting via local proxy…');

  try {
    const r = await fetch('/api/connect', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ host, port, user, pass })
    });
    const j = await r.json();
    if (!r.ok || j.error) throw new Error(j.error || r.statusText);
    DATA = j;
    setStatus('ok', 'Connected to ' + host + ':' + port + ' — all data loaded (REST API ' + (DATA._apiVersion||'?') + ').');
    renderAll();
  } catch(e) {
    setStatus('err', 'Error: ' + e.message);
  }
  document.getElementById('btn-connect').disabled = false;
}

// ── Helpers ──────────────────────────────────────────────────────────────────
function tick(v) { return v ? '<span class="tick" title="Yes">✔</span>' : '<span class="cross" title="No">✕</span>'; }
function fmtBytes(b) {
  if (!b || b === 0) return '—';
  const u = ['B','KB','MB','GB','TB','PB']; let i = 0;
  while (b >= 1024 && i < u.length-1) { b /= 1024; i++; }
  return b.toFixed(1) + ' ' + u[i];
}
// One date format everywhere (same as the reports): 29 Nov 2026 11:52
const _MON = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
const JOB_TYPE_LABELS = { VSphereBackup: 'VMware Backup', VSphereReplica: 'VMware Replication', HyperVBackup: 'Hyper-V Backup', HyperVReplica: 'Hyper-V Replication', BackupCopy: 'Backup Copy', FileBackup: 'File Share Backup', FileBackupCopy: 'File Share Backup Copy', ObjectStorageBackup: 'Object Storage Backup', WindowsAgentBackup: 'Windows Agent Backup', LinuxAgentBackup: 'Linux Agent Backup', WindowsAgentBackupServerPolicy: 'Windows Agent Policy (Servers)', WindowsAgentBackupWorkstationPolicy: 'Windows Agent Policy (Workstations)', LinuxAgentBackupServerPolicy: 'Linux Agent Policy (Servers)', LinuxAgentBackupWorkstationPolicy: 'Linux Agent Policy (Workstations)', EntraIDTenantBackup: 'Entra ID Backup', EntraIDAuditLogBackup: 'Entra ID Audit Log Backup', NutanixBackup: 'Nutanix AHV Backup', ProxmoxBackup: 'Proxmox VE Backup', SureBackup: 'SureBackup', CloudDirectorBackup: 'Cloud Director Backup' };
function jobTypeLabel(t) { const k = String(t || ''); return JOB_TYPE_LABELS[k] || k.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/V Sphere/g, 'VMware').replace(/Hyper V/g, 'Hyper-V') || '—'; }
const NICE_NAMES = { viproxy: 'VMware backup proxy', hvproxy: 'Hyper-V backup proxy', hvoffhostproxy: 'Hyper-V off-host proxy', generalpurposeproxy: 'General-purpose proxy', vihost: 'VMware host', vc: 'VMware vCenter Server', esx: 'VMware ESXi host', esxi: 'VMware ESXi host', hvserver: 'Hyper-V host', hvcluster: 'Hyper-V cluster', scvmm: 'SCVMM server', windowshost: 'Windows server', linuxhost: 'Linux server', smbserver: 'SMB server', nfsserver: 'NFS server', cloudhost: 'Cloud host', windowsphysical: 'Windows (agent)', linuxphysical: 'Linux (agent)', linuxphysicalppc: 'Linux on Power (agent)', customplatform: 'Custom platform', unstructureddata: 'File / object share', vmware: 'VMware vSphere', hyperv: 'Hyper-V', nutanixahv: 'Nutanix AHV', proxmox: 'Proxmox VE', entraid: 'Microsoft Entra ID', vcd: 'VMware Cloud Director', ahv: 'Nutanix AHV', ec2: 'Amazon EC2', azure: 'Microsoft Azure', gcp: 'Google Cloud' };
function niceName(v) { const k = String(v ?? '').trim(); if (!k) return '—'; const n = NICE_NAMES[k.toLowerCase()]; if (n) return n; if (/^[A-Z0-9_]+$/.test(k) && k.length > 3) return k.charAt(0) + k.slice(1).toLowerCase(); return k.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2').replace(/\bV Sphere\b/g, 'vSphere').replace(/\bHyper V\b/g, 'Hyper-V'); }
function platformLabel(v) { return niceName(v); }
function jobEncCount() { const f = items(DATA.jobDetails).map(j => j?.storage?.advancedSettings?.storageData?.encryption?.isEnabled).filter(v => typeof v === 'boolean'); return { enc: f.filter(Boolean).length, known: f.length }; }
function yesNo(v) { return v === true || /^(true|yes|enabled)$/i.test(String(v)) ? 'Yes' : v === false || /^(false|no|disabled)$/i.test(String(v)) ? 'No' : (v == null || v === '' ? '—' : String(v)); }
function fmtDate(s) { if (!s) return '—'; const d = s instanceof Date ? s : new Date(s); if (isNaN(d) || d.getFullYear() < 1971) return '—'; return `${String(d.getDate()).padStart(2,'0')} ${_MON[d.getMonth()]} ${d.getFullYear()} ${String(d.getHours()).padStart(2,'0')}:${String(d.getMinutes()).padStart(2,'0')}`; }
function pct(used, total) { if (!total) return 0; return Math.round(used/total*100); }
function items(d) {
  if (!d) return [];
  if (d._error) return [];
  if (Array.isArray(d)) return d;
  if (d.data && Array.isArray(d.data)) return d.data;
  for (const key of Object.keys(d)) { if (Array.isArray(d[key])) return d[key]; }
  return [];
}
function errNote(key) {
  const d = DATA[key];
  if (!d || !d._error) return '';
  return `<div class="api-note"><strong>Note:</strong> This information could not be read from the VBR server (${escapeHtml(String(d._error))}).</div>`;
}
function kv(k, v) {
  return `<div class="kv-row"><span class="kv-key">${k}</span><span class="kv-val">${v===true?'Yes':v===false?'No':v}</span></div>`;
}
function safeJson(obj, maxChars=30000) {
  try {
    // For arrays, cap at first 20 items to avoid browser freeze
    const target = Array.isArray(obj) ? obj.slice(0,20) : obj;
    const s = JSON.stringify(target, null, 2);
    if (s.length <= maxChars) return Array.isArray(obj) && obj.length>20 ? s+`\n\n// ... ${obj.length-20} more items truncated` : s;
    return s.substring(0, maxChars) + '\n\n// ... truncated (too large to display)';
  } catch(e) { return '// Error serializing: '+e.message; }
}

function strVal(v) {
  if (v === null || v === undefined) return '';
  if (typeof v === 'object') {
    if (v.result !== undefined) return String(v.result);
    return JSON.stringify(v);
  }
  return String(v);
}
function resultMsg(v) {
  if (!v) return '';
  if (typeof v === 'object' && v.message) return v.message;
  return '';
}
function resultCls(r) {
  const s = strVal(r).replace(/\s/g,'');
  return 'result-' + (s||'unknown');
}

// ── Derived jobs: /api/v1/jobs → /api/v1/jobs/states → sessions fallback ─────
function derivedJobs() {
  const primary = [
    ...items(DATA.jobs),
    ...items(DATA.jobTypeSupplement)
  ];
  const states = items(DATA.jobStates);
  const byId = new Map(), byName = new Map();
  const keyId = x => String(x?.id || x?.jobId || '').toLowerCase();
  const keyName = x => String(x?.name || x?.jobName || '').toLowerCase();

  // Keep full job configuration from /api/v1/jobs as the preferred record,
  // while filling status/last-run fields from /api/v1/jobs/states.
  primary.forEach(j => {
    const id = keyId(j), name = keyName(j);
    if (id) byId.set(id, {...j});
    else if (name) byName.set(name, {...j});
  });
  states.forEach(st => {
    const id = keyId(st), name = keyName(st);
    const existing = (id && byId.get(id)) || (name && byName.get(name));
    if (existing) {
      const merged = {
        ...st, ...existing,
        lastResult: existing.lastResult ?? st.lastResult ?? st.result,
        lastRun: existing.lastRun ?? st.lastRun,
        status: existing.status ?? st.status,
        repositoryName: existing.repositoryName ?? st.repositoryName,
        objectsCount: existing.objectsCount ?? st.objectsCount
      };
      if (id) byId.set(id, merged);
      else if (name) byName.set(name, merged);
    } else {
      const repoId = st.repositoryId || st.targetRepositoryId || st.targetId ||
        st.repository?.id || st.targetLocation?.id;
      const repo = items(DATA.repos).find(r=>String(r.id||'').toLowerCase()===String(repoId||'').toLowerCase());
      const repoName = repo?.name || st.targetName || st.repositoryName ||
        st.targetRepositoryName || st.repository?.name || st.targetLocation?.name ||
        (typeof st.targetLocation === 'string' ? st.targetLocation : null);
      const record = {
        ...st,
        id: st.id || st.jobId || null,
        name: st.name || st.jobName || '—',
        type: st.type || st.workload || st.jobType || '—',
        platform: st.platform || st.platformName || st.workload || '—',
        lastResult: st.lastResult || st.result || st.status,
        lastRun: st.lastRun || st.lastRunTime || null,
        repositoryName: repoName || st.repositoryName,
        _fromStates: true
      };
      if (id) byId.set(id, record);
      else if (name) byName.set(name, record);
    }
  });

  const merged = [...byId.values(), ...byName.values()];
  if (merged.length) return merged;

  // Last resort: derive jobs from session history only when both REST job
  // collections are unavailable.
  const backupTypes = new Set(['BackupJob','AgentBackup','EpAgentBackup','FilesBackup','PlatformBackupJob','EndpointBackup','IrisBackup','BackupCopyJob']);
  const map = {};
  items(DATA.sessions).forEach(sess => {
    if (!backupTypes.has(sess.sessionType)) return;
    const baseName = (sess.name||'').replace(/\s*\((Incremental|Full|Synthetic Full|Transform)\)\s*$/i,'').trim();
    const jid = sess.jobId || baseName || sess.name;
    if (!jid || map[jid]) return;
    map[jid] = {
      id: sess.jobId || null, name: baseName||sess.name, jobId: jid,
      type: sess.jobType||sess.sessionType, platform: sess.platformName||sess.platform,
      lastResult: sess.result, lastRun: sess.endTime||sess.creationTime
    };
  });
  return Object.values(map);
}

// ── Render all ───────────────────────────────────────────────────────────────
// VBR fills empty descriptions with "Created by DOMAIN\user at <date>". That reveals a user name, so it is blanked everywhere.
// VBR returns file-share (NAS) restore points without backupObjectId and names each one "<share> Id: 29".
// Link such points to their backup object (same backup + base name, or the only object of that backup).
// Same rule as the PDF: an object backed up by several jobs counts once.
function uniqueObjectCount(list) { return new Set((list || []).map(o => o.objectId || o.computerId || o.name || o.id).filter(Boolean).map(x => String(x).toLowerCase())).size; }
function rpBaseName(n) { return String(n || '').replace(/\s+Id:\s*\d+\s*$/i, ''); }
function linkRestorePointsToObjects(D) {
  const objs = (D?.backupObjects?.data) || (Array.isArray(D?.backupObjects) ? D.backupObjects : []);
  if (!objs.length) return;
  const byBackup = {};
  objs.forEach(o => { const k = String(o.backupId || '').toLowerCase(); if (k) (byBackup[k] ||= []).push(o); });
  ['restorePoints', 'restorePointsRecent'].forEach(key => {
    const list = (D?.[key]?.data) || (Array.isArray(D?.[key]) ? D[key] : []);
    list.forEach(p => {
      if (!p || p.backupObjectId) return;
      const cand = byBackup[String(p.backupId || '').toLowerCase()] || [];
      const base = rpBaseName(p.name).toLowerCase();
      const o = cand.find(x => String(x.name || '').toLowerCase() === base) || (base !== String(p.name || '').toLowerCase() && cand.length === 1 ? cand[0] : null);
      if (!o) return;
      p.backupObjectId = o.id;
      if (p.name !== o.name) { p.pointLabel = p.name; p.name = o.name; }
    });
  });
}
function scrubAutoDescriptions(o, depth = 0) {
  if (!o || typeof o !== 'object' || depth > 12) return;
  if (Array.isArray(o)) { o.forEach(x => scrubAutoDescriptions(x, depth + 1)); return; }
  for (const k of Object.keys(o)) {
    const v = o[k];
    if (k === 'description' && typeof v === 'string' && /^\s*Created by .+ at .+$/i.test(v)) o[k] = '';
    else if (v && typeof v === 'object') scrubAutoDescriptions(v, depth + 1);
  }
}
function renderAll() {
  try { scrubAutoDescriptions(DATA); } catch (e) {}
  try { linkRestorePointsToObjects(DATA); } catch (e) {}
  renderOverview(); renderServer(); renderProxies(); renderRepos();
  renderSobr(); renderManaged(); renderWan(); renderWorkload(); renderJobs(); renderSessions();
  renderBackupInventory(); renderRestorePointHealth(); renderReplication(); renderConfigSecurity();
  renderSecurity(); renderMalware(); renderLicense(); renderDebug();
  // The local PowerShell server answers one request at a time. Capacity is therefore only
  // calculated when a job is expanded, and session metrics are fetched for the latest
  // data-protection sessions only, in a background queue that pauses while the user waits
  // for something (restore points, capacity), so on-demand lists load immediately.
  if (!window.__VEEAMSCOPE_EXPORT_DATA__) loadAllSessionMetrics(metricSessionsToLoad());
}

function renderOverview() {
  const jobs = derivedJobs(), sess = items(DATA.sessions);
  const proxies = items(DATA.proxies), repos = items(DATA.repos);
  // Backup results: the 30-day data-protection summary when available, otherwise the
  // data-protection sessions among those fetched (system tasks are not counted).
  const SS = DATA.sessionSummary && !DATA.sessionSummary._error && Number.isFinite(Number(DATA.sessionSummary.count)) ? DATA.sessionSummary : null;
  const protSess = sess.filter(s=>/^(BackupJob|BackupCopyJob|ReplicaJob|AgentBackup|AgentPolicy|EndpointBackup|CopyBackup|PlatformBackupJob|PlatformSnapshotJob|PlatformSnapshotCopyJob|UnstructuredDataBackupCopy|ArchiveBackup|SqlLogBackup|OracleLogBackup|PostgreSqlLogBackup)$/i.test(String(s.sessionType||'')));
  const success = SS ? Number(SS.success)||0 : protSess.filter(s=>strVal(s.result).toLowerCase()==='success').length;
  const failed  = SS ? Number(SS.failed)||0  : protSess.filter(s=>strVal(s.result).toLowerCase()==='failed').length;
  const warning = SS ? Number(SS.warning)||0 : protSess.filter(s=>strVal(s.result).toLowerCase()==='warning').length;
  const backupCount = SS ? Number(SS.count)||0 : protSess.length;
  const backupScope = SS ? 'last 30 days' : 'of fetched sessions';
  document.getElementById('badge-jobs').textContent     = jobs.length;
  document.getElementById('badge-sessions').textContent = sess.length;
  let HM = null; try { HM = buildHealthModel({}); } catch (e) { console.warn('Health score unavailable:', e); }
  const hsCls = HM ? ({ good: 'green', warn: 'orange', bad: 'red' }[HM.scoreTone]) : '';
  const healthBanner = HM ? `<div class="hs-banner hs-${HM.scoreTone}">
      <div class="hs-score"><div class="card-label">Health score</div><div class="hs-num ${hsCls}">${HM.healthScore}<small>/100</small></div></div>
      <div class="hs-body"><div class="hs-status ${({ good: 'green', warn: 'orange', bad: 'red' }[HM.overall.tone])}">${escapeHtml(HM.overall.label)}</div>
        <div class="hs-counts"><span class="hs-c red">${HM.sevCount.High} high</span><span class="hs-c orange">${HM.sevCount.Medium} medium</span><span class="hs-c blue">${HM.sevCount.Low} low</span><span class="hs-c green">${HM.passed.length} passed</span></div>
        ${HM.biggestRisk ? `<div class="hs-risk"><b>Biggest risk:</b> ${escapeHtml(HM.biggestRisk.title)} — ${escapeHtml(HM.biggestRisk.detail)}</div>` : '<div class="hs-risk">No issues were detected by the automated checks.</div>'}</div>
    </div>` : '';
  const sevCls = { High: 'red', Medium: 'orange', Low: 'blue' };
  const findRows = HM ? HM.findings.map((f, i) => `<tr class="hs-f${i >= 5 ? ' hs-more' : ''}"${i >= 5 ? ' style="display:none"' : ''}>
      <td><span class="hs-c ${sevCls[f.sev] || 'blue'}">${escapeHtml(f.sev)}</span></td><td style="color:var(--text-dim)">${escapeHtml(f.area)}</td>
      <td><div style="font-weight:600;color:var(--white)">${escapeHtml(f.title)}</div><div style="color:var(--text-dim);font-size:11.5px;margin-top:2px">${escapeHtml(f.detail)}</div></td>
      <td style="font-size:11.5px">${escapeHtml(f.rec || '')}</td></tr>`).join('') : '';
  const findingsBox = HM && HM.findings.length ? `<div class="tbl-wrap hs-findings"><div class="tbl-title">What needs attention (${HM.findings.length}) <span style="color:var(--text-dim);font-weight:400;font-size:11px">— sorted by priority, highest first</span></div>
      <table><thead><tr><th style="width:90px">Priority</th><th style="width:110px">Area</th><th>Finding</th><th style="width:34%">Recommended action</th></tr></thead><tbody>${findRows}</tbody></table>
      ${HM.findings.length > 5 ? `<button class="btn-dim hs-toggle" onclick="const more=[...document.querySelectorAll('.hs-more')];const open=more[0].style.display!=='none';more.forEach(r=>r.style.display=open?'none':'');this.textContent=open?'Show all ${HM.findings.length} findings':'Show top 5 only'">Show all ${HM.findings.length} findings</button>` : ''}</div>` : '';
  document.getElementById('overview-body').innerHTML = `${healthBanner}${findingsBox}
    <div class="card-grid">
      <div class="card"><div class="card-label">Unique Jobs</div><div class="card-value">${jobs.length}</div></div>
      <div class="card"><div class="card-label">Backup Sessions</div><div class="card-value">${backupCount.toLocaleString('en-US')}</div><div class="card-detail">${backupScope}</div></div>
      <div class="card"><div class="card-label">Successful</div><div class="card-value green">${success.toLocaleString('en-US')}</div><div class="card-detail">${backupScope}</div></div>
      <div class="card"><div class="card-label">Failed</div><div class="card-value ${failed>0?'red':''}">${failed.toLocaleString('en-US')}</div><div class="card-detail">${backupScope}</div></div>
      <div class="card"><div class="card-label">Warning</div><div class="card-value ${warning>0?'orange':''}">${warning.toLocaleString('en-US')}</div><div class="card-detail">${backupScope}</div></div>
      <div class="card"><div class="card-label">Proxies</div><div class="card-value">${proxies.length}</div></div>
      <div class="card"><div class="card-label">Repositories</div><div class="card-value">${repos.length}</div></div>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Recent Backup Sessions (last 20)</div>
    <table><thead><tr><th>Job Name</th><th>Type</th><th>Platform</th><th>Start</th><th>End</th><th>Result</th></tr></thead>
    <tbody>${sess.filter(isDataSession).slice(0,20).map(s=>{
      const res=s.result||s.state;
      return `<tr>
        <td>${s.name||s.jobName||'—'}</td>
        <td style="font-size:11px">${escapeHtml(jobTypeLabel(s.sessionType||s.jobType||s.type))}</td>
        <td style="font-size:11px">${escapeHtml(platformLabel(s.platformName))}</td>
        <td style="font-size:11px">${fmtDate(s.creationTime||s.startTime)}</td>
        <td style="font-size:11px">${fmtDate(s.endTime)}</td>
        <td><span class="${resultCls(res)}" title="${resultMsg(res)}">${strVal(res)||'—'}</span></td>
      </tr>`;}).join('')||'<tr><td colspan="6" style="text-align:center;color:var(--text-dim)">No sessions</td></tr>'}
    </tbody></table></div>`;
}

function haClusterInfo(response) {
  // GET /api/v1/highAvailabilityCluster (VBR 13.1 Linux appliance). 404 = no HA cluster configured.
  if (!response) return { state: 'none' };
  if (response._error) return { state: /404|not found|not configured|not enabled/i.test(String(response._error)) ? 'none' : 'error', error: String(response._error) };
  const h = response.data && !Array.isArray(response.data) ? response.data : response;
  const nodes = [h.primaryNode, h.secondaryNode].filter(Boolean);
  if (!(h.id || h.clusterDnsName || h.clusterEndpoint || nodes.length)) return { state: 'none' };
  const st = h.states || {};
  const busy = ['isCreationInProgress','isFailoverInProgress','isRemovalInProgress','isClusterEndpointMigrationInProgress','isSecondaryReinitInProgress','isMaintenanceInProgress'].filter(k => st[k] === true);
  const nodeBad = nodes.some(n => n.state && !/running|streaming|online|healthy/i.test(n.state)) || nodes.length < 2;
  const health = st.isOnline === false ? 'Offline' : busy.length ? 'Operation in progress' : nodeBad ? 'Degraded' : 'Healthy';
  return { state: 'cluster', h, nodes, st, busy, health, ok: health === 'Healthy' };
}
function renderHaServerInfo(response) {
  const I = haClusterInfo(response);
  const box = inner => `<div class="tbl-wrap" style="margin-top:14px"><div class="tbl-title">High Availability (VBR appliance)</div><div class="info-kv" style="padding:12px">${inner}</div></div>`;
  if (I.state === 'none') return box(kv('HA cluster', 'Not configured') + '<div style="color:var(--text-dim);font-size:11px;padding:6px 2px 0">Optional. A two-node HA cluster protects the backup server itself against a node failure.</div>');
  if (I.state === 'error') return box(kv('HA cluster', 'Status could not be read'));
  const { h, nodes, st, busy, health } = I;
  const hc = { Healthy: 'var(--green)', Degraded: 'var(--orange)', 'Operation in progress': 'var(--orange)', Offline: 'var(--red)' }[health];
  const busyTxt = busy.map(k => k.replace(/^is|InProgress$/g, '').replace(/([A-Z])/g, ' $1').trim().toLowerCase()).join(', ');
  return box(
    kv('HA cluster', `<span style="color:${hc};font-weight:700">${escapeHtml(health)}</span>`) +
    (h.name ? kv('Cluster name', escapeHtml(h.name)) : '') +
    (h.clusterDnsName ? kv('DNS name', escapeHtml(h.clusterDnsName)) : '') +
    (h.clusterEndpoint ? kv('Cluster IP', escapeHtml(h.clusterEndpoint)) : '') +
    (h.isCrossSubnetMode !== undefined ? kv('Cross-subnet mode', h.isCrossSubnetMode ? 'Yes' : 'No') : '') +
    (busyTxt ? kv('In progress', escapeHtml(busyTxt)) : '') +
    (st.lastOnlineTimeUtc ? kv('Last online', fmtDate(st.lastOnlineTimeUtc)) : '') +
    (nodes.length ? `<table style="margin-top:10px"><thead><tr><th>Node</th><th>Role</th><th>State</th><th>Address</th><th style="text-align:right">Lag</th></tr></thead><tbody>${nodes.map(n => {
      const good = /running|streaming|online|healthy/i.test(n.state || '');
      return `<tr><td>${escapeHtml(n.fqdn || n.name || 'Node')}</td><td>${escapeHtml(n.role === 'Leader' ? 'Primary (leader)' : n.role === 'SyncStandby' ? 'Secondary (sync standby)' : (n.role || '—'))}</td><td style="color:${good ? 'var(--green)' : 'var(--orange)'}">${escapeHtml(n.state || '—')}</td><td>${escapeHtml(n.ipAddress || '—')}</td><td style="text-align:right">${n.lagMb !== undefined && n.lagMb !== null ? escapeHtml(n.lagMb + ' MB') : '—'}</td></tr>`;
    }).join('')}</tbody></table>` : ''));
}
function renderServer() {
  const si = (DATA.serverInfo&&!DATA.serverInfo._error) ? DATA.serverInfo : {};
  const cb = (DATA.configBackup&&!DATA.configBackup._error) ? DATA.configBackup : {};
  const siName     = si.name||'—';
  const siVer      = si.buildVersion||si.buildNumber||'—';
  const siOS       = si.platform||si.osType||'—';
  const siDbType   = si.databaseVendor||si.databaseType||'—';
  const siDbSrv    = si.sqlServerName||si.databaseServerName||si.postgresServerName||(si.databaseVendor?'local':null)||'—';
  const siDbVer    = si.sqlServerVersion||si.databaseVersion||'—';
  const siDbSchema = si.databaseSchemaVersion||'—';
  const siCores    = si.cpuCount||null;
  const siPatches  = Array.isArray(si.patches) ? (si.patches.length ? si.patches.map(p=>typeof p==='object'?(p.name||p.version||p.buildNumber||JSON.stringify(p)):p).join(', ') : 'None') : '—';
  const siReg      = si.veeamRegistration ? (si.veeamRegistration.isRegistered ? 'Registered' : 'Not registered') : '—';
  const stm        = (DATA.serverTime&&!DATA.serverTime._error) ? DATA.serverTime : {};
  const siTime     = stm.serverTime ? fmtDate(stm.serverTime) : '—';
  const siTz       = stm.ianaTimeZoneId||(typeof stm.timeZone==='string'?stm.timeZone:'')||'—';
  const cbEmpty    = Object.keys(cb).length === 0;
  const cbEnabled  = cb.isEnabled??cb.enabled??false;
  const cbResult   = strVal(cb.lastResult||cb.lastResultType||cb.lastSessionResult)||
                     (cb.lastSuccessfulBackup?.lastSuccessfulTime ? 'Success' : '—');
  const cbEnc      = cb.encryption?.isEnabled??cb.isEncrypted??cb.encrypted??false;
  const cbRepoId   = cb.backupRepositoryId||cb.targetRepositoryId||null;
  const cbTarget   = cbRepoId
    ? (items(DATA.repos).find(r=>r.id===cbRepoId)?.name || cbRepoId.substring(0,12)+'…')
    : (cb.targetLocation||cb.repositoryName||cb.target||cb.repository?.name||'—');
  const cbPoints   = cb.restorePointsToKeep??cb.keepLastNRestorePoints??cb.restorePointsCount??'—';
  const sch        = cb.schedule||{};
  const cbAuto     = sch.runAutomatically ?? sch.scheduleOptions?.runAutomatically;
  const cbSchedule = cbAuto === false || sch.daily?.isEnabled === false || sch.isEnabled === false || sch.isDisabled === true
    ? '<span style="color:var(--red);font-weight:700">Disabled</span>'
    : sch.daily?.isEnabled
      ? `Daily at ${sch.daily.localTime||'?'}`
      : sch.monthly?.isEnabled ? 'Monthly' : '—';
  const cbLast     = cb.lastSuccessfulBackup?.lastSuccessfulTime||cb.lastSuccessfulTime||cb.lastSuccessfulBackupTime||cb.lastRunTime||'';
  document.getElementById('server-body').innerHTML = `
    ${errNote('serverInfo')}${errNote('serverTime')}${errNote('configBackup')}
    <div class="overview-grid">
      <div><div class="tbl-wrap"><div class="tbl-title">Backup Server</div>
        <div class="info-kv" style="padding:12px">
          ${kv('Name', siName)}
          ${kv('Version', siVer)}
          ${kv('OS', siOS)}
          ${kv('DB Type', siDbType)}
          ${kv('DB Server', siDbSrv)}
          ${kv('DB Version', siDbVer)}
          ${kv('DB Schema', siDbSchema)}
          ${siCores ? kv('CPU Cores', siCores) : ''}
          ${kv('Patches', siPatches)}
          ${kv('Veeam Registration', siReg)}
          ${kv('Server Time', siTime)}
          ${kv('Time Zone', siTz)}
        </div></div></div>
      <div><div class="tbl-wrap"><div class="tbl-title">Configuration Backup</div>
        <div class="info-kv" style="padding:12px">
          ${cbEmpty
            ? '<div style="color:var(--text-dim);font-size:11px;padding:8px 0">Configuration Backup data not available in this VBR version.</div>'
            : kv('Enabled', tick(cbEnabled))
              + kv('Last Result', cbResult)
              + kv('Encrypted', tick(cbEnc))
              + kv('Target Repo', cbTarget)
              + kv('Schedule', cbSchedule)
              + kv('Restore Points', String(cbPoints))
              + kv('Last Successful', fmtDate(cbLast))
          }
        </div></div>
        ${String(si.platform||si.osType||'').toLowerCase()==='linux' ? renderHaServerInfo(DATA.haCluster) : ''}</div>
    </div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw serverInfo JSON</div>
    <div class="raw-panel">${safeJson({serverInfo:si, configBackup:cb, haCluster:DATA.haCluster||null})}</div>`;
}

function renderProxies() {
  const list = items(DATA.proxies);
  document.getElementById('proxies-body').innerHTML = `
    ${errNote('proxies')}
    <div class="card-grid"><div class="card"><div class="card-label">Total Proxies</div><div class="card-value">${list.length}</div></div></div>
    <div class="tbl-wrap"><div class="tbl-title">Proxy Servers</div>
    <table><thead><tr><th>Name</th><th>Type</th><th>Host</th><th>Max Tasks</th><th>Transport Mode</th><th>Enabled</th></tr></thead>
    <tbody>${list.length ? list.map(p=>{
      const srv = p.server||{};
      const maxT  = srv.maxTaskCount??p.maxTaskCount??p.maxConcurrentTaskCount??p.viOptions?.maxTaskCount??'—';
      const tMode = srv.transportMode||p.transportMode||p.viOptions?.transportMode||'Auto';
      const host  = srv.hostName||p.hostName||'—';
      return `<tr>
        <td>${p.name||'—'}</td>
        <td>${escapeHtml(niceName(p.type||p.proxyType))}</td>
        <td>${host}</td>
        <td>${maxT}</td>
        <td>${escapeHtml(niceName(tMode))}</td>
        <td>${tick(p.isEnabled!==false)}</td>
      </tr>`;
    }).join('') : '<tr><td colspan="6" style="text-align:center;color:var(--text-dim)">None found</td></tr>'}
    </tbody></table></div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw proxies JSON</div>
    <div class="raw-panel">${safeJson(list)}</div>`;
}

function repoBytes(r) {
  const st   = r._state||{};          // data merged from /repositories/states
  const repo = r.repository||{};
  // States endpoint uses 'freeGB' (not freeSpaceGB)
  const capGB  = st.capacityGB  ??r.capacityGB  ??repo.capacityGB  ??r.totalSpaceGb  ??null;
  const freeGB = st.freeGB      ??st.freeSpaceGB ??r.freeSpaceGB   ??repo.freeSpaceGB ??r.freeSpaceGb??null;
  const usedGB = st.usedSpaceGB ??r.usedSpaceGB  ??repo.usedSpaceGB??null;
  if (capGB !== null) {
    const f = freeGB !== null ? freeGB : (usedGB !== null ? capGB - usedGB : 0);
    return { cap: capGB*1073741824, free: f*1073741824 };
  }
  const capB  = r.capacity  ??repo.capacity  ??r.totalSize    ??0;
  const freeB = r.freeSpace ??repo.freeSpace ??r.availableSize??0;
  if (capB > 0 && capB < 100000) return { cap: capB*1073741824, free: freeB*1073741824 };
  return { cap: capB, free: freeB };
}

// ERepositoryType values renamed in rev2 (old names kept so rev1 data still displays)
const REPO_TYPE_NAMES = {
  DDBoost:'Dell Data Domain', DellDataDomain:'Dell Data Domain',
  HPStoreOnceIntegration:'HPE StoreOnce', HPEStoreOnce:'HPE StoreOnce',
  Quantum:'Quantum DXi', QuantumDXi:'Quantum DXi',
  SmartObjectS3:'S3 Integrated', S3Integrated:'S3 Integrated',
  VeeamDataCloudVaultArchive:'Veeam Data Cloud Vault Archive', VeeamDataCloudVault:'Veeam Data Cloud Vault',
  WinLocal:'Windows server', LinuxLocal:'Linux server', LinuxHardened:'Hardened Linux repository', Smb:'SMB share', Nfs:'NFS share',
  AmazonS3:'Amazon S3', AmazonS3Glacier:'Amazon S3 Glacier', AmazonSnowballEdge:'AWS Snowball Edge', AzureBlob:'Azure Blob', AzureArchive:'Azure Archive', AzureDataBox:'Azure Data Box',
  GoogleCloud:'Google Cloud Storage', IBMCloud:'IBM Cloud Object Storage', S3Compatible:'S3 Compatible', WasabiCloud:'Wasabi Cloud', ExaGrid:'ExaGrid', Fujitsu:'Fujitsu ETERNUS', Infinidat:'Infinidat', ExtendableRepository:'Scale-out repository'
};
function repoTypeName(t) { return REPO_TYPE_NAMES[t] || (t ? niceName(t) : '—'); }

// Build repository -> SOBR membership from the SOBR configuration payload.
// Handles the common VBR response shapes for Performance, Capacity and Archive extents.
function buildSobrExtentLookup(sobrs) {
  const lookup = {};
  const add = (extent, sobr, tier) => {
    if (!extent) return;
    const id = typeof extent === 'string' ? extent :
      (extent.repositoryId || extent.extentId || extent.id ||
       extent.repository?.id || extent.backupRepository?.id);
    if (!id) return;
    const entry = { name: sobr.name || 'Unnamed SOBR', tier: tier || 'Extent' };
    if (!lookup[id]) lookup[id] = [];
    if (!lookup[id].some(x => x.name === entry.name && x.tier === entry.tier))
      lookup[id].push(entry);
  };
  const walk = (node, sobr, tier) => {
    if (!node) return;
    if (Array.isArray(node)) { node.forEach(x => walk(x, sobr, tier)); return; }
    if (typeof node !== 'object') return;
    Object.keys(node).forEach(key => {
      const value = node[key];
      if (/extent/i.test(key)) {
        const tierName = /archive/i.test(key) ? 'Archive' :
          /capacity/i.test(key) ? 'Capacity' : 'Performance';
        if (Array.isArray(value)) value.forEach(x => add(x, sobr, tierName));
        else if (value && typeof value === 'object') {
          if (value.id || value.repositoryId || value.extentId || value.repository?.id)
            add(value, sobr, tierName);
          else walk(value, sobr, tierName);
        } else if (typeof value === 'string') add(value, sobr, tierName);
      } else if (value && typeof value === 'object') {
        walk(value, sobr, tier);
      }
    });
  };
  (sobrs || []).forEach(s => walk(s, s, null));
  return lookup;
}

function firstDefined(obj, paths) {
  for (const path of paths) {
    let v = obj;
    for (const part of path.split('.')) v = v && typeof v === 'object' ? v[part] : undefined;
    if (v !== undefined && v !== null && v !== '') return v;
  }
  return undefined;
}
function nestedFind(obj, names, depth=0) {
  if (!obj || typeof obj !== 'object' || depth > 5) return undefined;
  for (const [k,v] of Object.entries(obj)) {
    if (names.some(n => k.toLowerCase() === n.toLowerCase()) && v !== undefined && v !== null && v !== '') return v;
  }
  for (const v of Object.values(obj)) {
    if (v && typeof v === 'object') { const found = nestedFind(v, names, depth+1); if (found !== undefined) return found; }
  }
  return undefined;
}
function displayConfigValue(v) {
  if (v === undefined || v === null || v === '') return 'Not available';
  if (typeof v === 'boolean') return v ? 'Enabled' : 'Disabled';
  if (Array.isArray(v)) return v.length ? v.map(x => typeof x === 'object' ? (x.name||x.hostName||x.displayName||x.id||JSON.stringify(x)) : String(x)).join(', ') : 'None configured';
  if (typeof v === 'object') return v.name||v.hostName||v.displayName||v.serverName||v.id||JSON.stringify(v);
  return String(v);
}
function repoGatewayInfo(r) {
  // Repository list responses can omit provider-specific configuration. Prefer
  // the per-repository detail response when available, without losing list fields.
  const detail = items(DATA.repoDetails).find(x => String(x.id||'').toLowerCase() === String(r.id||'').toLowerCase()) || {};
  r = Object.assign({}, r, detail);
  const repo = r.repository || {};
  const settings = r.objectStorage || r.objectStorageSettings || r.cloudRepository || r.deduplicationStorage || repo.objectStorage || repo;
  const connection = firstDefined(r, ['connectionType','connectionMode','repository.connectionType','repository.connectionMode','objectStorage.connectionType','objectStorage.connectionMode','objectStorageSettings.connectionType','objectStorageSettings.connectionMode']) ?? nestedFind(settings,['connectionType','connectionMode']);
  const type = String(r.type||'');
  const needsGateway = /DataDomain|StoreOnce|ObjectStorage|AmazonS3|AzureBlob|S3Compatible|GoogleCloud|IBMCloud|Wasabi|Cloud/i.test(type);

  // Gateway selection is distinct from object-storage Direct/Gateway connection mode.
  // VBR may represent automatic selection as a flag/enum, or explicit selection as a server list.
  const selectionRoot = r.gatewayServerSettings || r.gatewayServerOptions || r.gatewaySelection ||
    r.repository?.gatewayServerSettings || r.objectStorage?.gatewayServerSettings ||
    r.objectStorageSettings?.gatewayServerSettings || settings;
  const automaticFlag = firstDefined(r, [
    'isAutomaticGatewaySelection','automaticGatewaySelection','useAutomaticGatewaySelection',
    'gatewayServerSettings.isAutomatic','gatewayServerSettings.isAutomaticSelection','gatewayServerSettings.autoSelectEnabled','gatewayServer.autoSelectEnabled',
    'gatewayServerOptions.isAutomatic','gatewayServerOptions.isAutomaticSelection','gatewayServerOptions.autoSelectEnabled',
    'gatewaySelection.isAutomatic','gatewaySelection.isAutomaticSelection','gatewaySelection.autoSelectEnabled',
    'objectStorage.gatewayServerSettings.isAutomatic','objectStorageSettings.gatewayServerSettings.isAutomatic'
  ]) ?? nestedFind(selectionRoot,['isAutomaticGatewaySelection','automaticGatewaySelection','useAutomaticGatewaySelection','isAutomaticSelection','isAutomatic','isAutoSelect','autoSelectEnabled']);
  const selectionMode = firstDefined(r, [
    'gatewaySelectionMode','gatewayServerSelectionMode','gatewayServerSettings.selectionMode',
    'gatewayServerOptions.selectionMode','gatewaySelection.mode','objectStorage.gatewayServerSettings.selectionMode',
    'objectStorageSettings.gatewayServerSettings.selectionMode'
  ]) ?? nestedFind(selectionRoot,['gatewaySelectionMode','gatewayServerSelectionMode','selectionMode']);
  const selectedServers = firstDefined(r, [
    'selectedGatewayServers','gatewayServers','gatewayServer','gatewayServerNames','gatewayServerName',
    'gatewayServerSettings.servers','gatewayServerSettings.selectedServers',
    'gatewayServerOptions.servers','gatewayServerOptions.selectedServers','gatewayServerSettings.serverIds','gatewayServerSettings.serverId','gatewayServer.serverIds','gatewayServer.serverId',
    'gatewaySelection.servers','gatewaySelection.selectedServers','gatewaySelection.serverIds','gatewaySelection.serverId',
    'objectStorage.gatewayServers','objectStorage.gatewayServer','objectStorageSettings.gatewayServers','objectStorageSettings.gatewayServer'
  ]) ?? nestedFind(selectionRoot,['selectedGatewayServers','gatewayServers','gatewayServerName','gatewayServerNames','selectedServers']);
  const modeText = String(selectionMode ?? '').toLowerCase();
  const isAutomatic = automaticFlag === true || /^(automatic|auto|automaticselection|autoselection)$/.test(modeText) ||
    (typeof automaticFlag === 'string' && /^(true|yes|automatic|auto)$/.test(automaticFlag.toLowerCase()));
  const isFixed = automaticFlag === false || (typeof automaticFlag === 'string' && /^(false|no|manual|fixed|selected)$/.test(automaticFlag.toLowerCase())) ||
    /^(manual|fixed|selected|specified|selectedservers)$/.test(modeText);
  let gateway;
  if (isAutomatic) gateway = 'Automatic';
  else if (selectedServers !== undefined && selectedServers !== null && selectedServers !== '') gateway = displayConfigValue(selectedServers);
  else if (isFixed) gateway = 'Fixed selection (server list not exposed by API)';
  else gateway = needsGateway ? 'Not exposed by VBR REST API' : 'Not applicable';

  return { connection: connection !== undefined ? displayConfigValue(connection) : (needsGateway ? 'Not exposed by VBR REST API' : 'Not applicable'), gateway };
}
function resolveInfrastructureServerName(value) {
  const id = typeof value === 'object' && value !== null
    ? (value.id || value.serverId || value.proxyId || value.hostId || value.managedServerId)
    : value;
  const direct = typeof value === 'object' && value !== null
    ? (value.name || value.hostName || value.serverName || value.displayName)
    : null;
  if (direct) return direct;
  if (!id) return null;

  const pools = [
    ...items(DATA.proxies),
    ...items(DATA.managed),
    ...items(DATA.managedDetails),
    ...items(DATA.proxyDetails)
  ];
  const norm = x => String(x ?? '').replace(/[{}]/g,'').toLowerCase();
  const match = pools.find(x => [
    x.id, x.serverId, x.proxyId, x.hostId, x.managedServerId,
    x.host?.id, x.server?.id, x.managedServer?.id
  ].some(v => norm(v) === norm(id)));
  return match?.name || match?.hostName || match?.serverName ||
    match?.displayName || match?.host?.name || match?.server?.name ||
    match?.managedServer?.name || String(id);
}

function guestProcessingInfo(job) {
  const gp = job?.guestProcessing || job?.guestProcessingOptions || job?.guestProcessingSettings;
  if (!gp || typeof gp !== 'object') return { app:'Not available', index:'Not available', proxy:'Not available', raw:null };
  const appCfg = gp.appAwareProcessing || gp.applicationAwareProcessing || {};
  const indexCfg = gp.guestFSIndexing || gp.guestFileSystemIndexing || gp.fileSystemIndexing || {};
  const app = firstDefined(gp,[
    'appAwareProcessing.isEnabled','applicationAwareProcessing.isEnabled',
    'appAwareProcessingEnabled','isApplicationAwareProcessingEnabled'
  ]);
  let index = firstDefined(gp,[
    'guestFSIndexing.isEnabled','guestFileSystemIndexing.isEnabled',
    'fileSystemIndexing.isEnabled','isGuestFileSystemIndexingEnabled'
  ]);
  if (index === undefined) index = firstDefined(indexCfg,['enabled','isEnabled']);
  const proxyCfg = gp.guestInteractionProxies || gp.guestInteractionProxySettings || {};
  let auto = firstDefined(gp,[
    'guestInteractionProxies.autoSelectEnabled','guestInteractionProxySettings.autoSelectEnabled',
    'guestInteractionProxies.isAutomatic','guestInteractionProxySettings.isAutomatic'
  ]);
  let ids = firstDefined(gp,[
    'guestInteractionProxies.proxyIds','guestInteractionProxies.serverIds','guestInteractionProxies.ids',
    'guestInteractionProxySettings.proxyIds','guestInteractionProxySettings.serverIds','guestInteractionProxySettings.ids'
  ]);
  let proxy = firstDefined(gp,['guestInteractionProxy','guestInteractionProxyName','guestInteractionProxyId']);
  if (auto === true) proxy = 'Automatic';
  else if (auto === false || (Array.isArray(ids) && ids.length)) {
    const list = Array.isArray(ids) ? ids : (ids ? [ids] : []);
    proxy = list.length ? list.map(resolveInfrastructureServerName).filter(Boolean).join(', ')
      : 'Fixed selection (server list not exposed by API)';
  } else if (proxy && typeof proxy === 'object') proxy = resolveInfrastructureServerName(proxy);
  else if (typeof proxy === 'string' && /^[0-9a-f]{8}-[0-9a-f-]{27,}$/i.test(proxy)) proxy = resolveInfrastructureServerName(proxy);
  return { app:displayConfigValue(app), index:displayConfigValue(index), proxy:displayConfigValue(proxy), raw:gp, appCfg, indexCfg };
}

// Flatten only values actually returned by the native REST response. Secret-bearing
// properties are never rendered; credential references are represented as configured.
function safeConfigLines(label, value) {
  const lines = [];
  const secretKey = /password|secret|token|private.?key|credential(id|name)?|account(id)?/i;
  const ignored = /^(id|uid|href|_links|typeDiscriminator)$/i;
  const walk = (path, v, depth=0) => {
    if (v === undefined || v === null || depth > 7 || secretKey.test(path.split(' — ').pop() || '')) return;
    if (typeof v === 'boolean') { lines.push(`${path}: ${v ? 'Enabled' : 'Disabled'}`); return; }
    if (typeof v === 'string' || typeof v === 'number') { if (String(v).trim()) lines.push(`${path}: ${String(v)}`); return; }
    if (Array.isArray(v)) {
      if (!v.length) { lines.push(`${path}: None configured`); return; }
      v.forEach((item,i)=>walk(`${path} ${i+1}`,item,depth+1)); return;
    }
    if (typeof v === 'object') Object.entries(v).forEach(([key,child])=>{
      if (ignored.test(key)) return;
      const nice=key.replace(/([a-z])([A-Z])/g,'$1 $2').replace(/^./,c=>c.toUpperCase());
      if (secretKey.test(key)) {
        if (child !== undefined && child !== null && child !== '') lines.push(`${path} — ${nice}: Configured (value hidden)`);
        return;
      }
      walk(`${path} — ${nice}`,child,depth+1);
    });
  };
  walk(label,value);
  return lines;
}
function guestApplicationSettingLines(job) {
  const gp = job?.guestProcessing || job?.guestProcessingOptions || job?.guestProcessingSettings;
  if (!gp || typeof gp !== 'object') return [];
  const app = gp.appAwareProcessing || gp.applicationAwareProcessing || {};
  const settings = app.appSettings || app.applicationSettings || gp.appSettings || gp.applicationSettings;
  const roots = [
    ['Per-VM application settings', settings],
    ['VSS processing', gp.vss || gp.vssSettings || app.vss || app.vssSettings],
    ['Transaction log processing', gp.transactionLogs || gp.transactionLogProcessing || app.transactionLogs],
    ['Guest credentials', gp.guestCredentials],
    ['Credentials per machine', gp.credentialsPerMachine],
    ['Guest interaction proxies', gp.guestInteractionProxies],
    ['SQL', gp.sql || gp.sqlSettings], ['Oracle', gp.oracle || gp.oracleSettings],
    ['SharePoint', gp.sharePoint || gp.sharepoint || gp.sharePointSettings],
    ['Scripts', gp.scripts || gp.scriptSettings]
  ].filter(([,v])=>v !== undefined && v !== null);
  return [...new Set(roots.flatMap(([label,value])=>safeConfigLines(label,value)))];
}
function guestIndexingSettingLines(job) {
  const gp=job?.guestProcessing || job?.guestProcessingOptions || job?.guestProcessingSettings;
  const cfg=gp?.guestFSIndexing || gp?.guestFileSystemIndexing || gp?.fileSystemIndexing;
  if (!cfg || typeof cfg !== 'object') return [];
  return safeConfigLines('Guest file system indexing options',cfg);
}
function maintenanceSettingLines(cfg) {
  if (!cfg || typeof cfg !== 'object') return [];
  const lines=[];
  const cadenceNames=['daily','weekly','monthly','yearly'];
  const label=s=>s[0].toUpperCase()+s.slice(1).toLowerCase();
  const walkNonSchedule=(path,obj)=>{
    if (!obj || typeof obj!=='object') return;
    for (const [key,value] of Object.entries(obj)) {
      if (value===undefined || value===null || cadenceNames.includes(key.toLowerCase()) || /^(isEnabled|enabled)$/i.test(key)) continue;
      const nice=key.replace(/([a-z])([A-Z])/g,'$1 $2').replace(/^./,c=>c.toUpperCase());
      if (/^(isEnabled|enabled)$/i.test(key)) { lines.push(`${path}: ${value?'Enabled':'Disabled'}`); continue; }
      if (typeof value==='boolean' || typeof value==='string' || typeof value==='number' || Array.isArray(value)) {
        lines.push(...safeConfigLines(`${path} — ${nice}`,value));
      } else if (typeof value==='object') {
        walkNonSchedule(`${path} — ${nice}`,value);
      }
    }
  };
  const defragKey=Object.keys(cfg).find(k=>/defragment.*compact/i.test(k));
  for (const [key,value] of Object.entries(cfg)) {
    if (value===undefined || value===null) continue;
    const nice=key.replace(/([a-z])([A-Z])/g,'$1 $2').replace(/^./,c=>c.toUpperCase());
    if (key===defragKey && value && typeof value==='object') {
      const base=value.isEnabled ?? value.enabled;
      if (base!==undefined) lines.push(`Full backup maintenance — ${nice}: ${base?'Enabled':'Disabled'}`);
      for (const cadence of cadenceNames) {
        const part=value[cadence];
        if (!part || typeof part!=='object') continue;
        const active=part.isEnabled ?? part.enabled;
        if (active!==undefined) lines.push(`Full backup maintenance — ${nice} — ${label(cadence)}: ${active?'Enabled':'Disabled'}`);
      }
      // Keep non-cadence scalar options, but never emit day/month selectors.
      const nonSchedule={};
      for (const [k,v] of Object.entries(value)) if (!cadenceNames.includes(k.toLowerCase())) nonSchedule[k]=v;
      walkNonSchedule(`Full backup maintenance — ${nice}`,nonSchedule);
    } else {
      lines.push(...safeConfigLines(`Full backup maintenance — ${nice}`,value));
    }
  }
  return lines;
}

function jobAdvancedSettingLines(job) {
  const storage=job?.storage || job?.storageOptions || {};
  const advanced=storage.advancedSettings || job?.advancedSettings || {};
  const lines=[];
  const cadenceNames=['daily','weekly','monthly'];
  const cadenceLabel=s=>s[0].toUpperCase()+s.slice(1);
  const summarizeFull=(label,cfg)=>{
    if (!cfg || typeof cfg!=='object') return;
    const enabled=cfg.isEnabled ?? cfg.enabled;
    if (enabled!==undefined) lines.push(`${label}: ${enabled?'Enabled':'Disabled'}`);
    for (const cadence of cadenceNames) {
      const part=cfg[cadence];
      if (!part || typeof part!=='object') continue;
      const active=part.isEnabled ?? part.enabled;
      if (active!==undefined) lines.push(`${label} ${cadenceLabel(cadence)}: ${active?'Enabled':'Disabled'}`);
    }
  };
  // Recurring configurations must be summarized by cadence only. Do not
  // recursively print stale day/month selectors from disabled schedules.
  const summarizeHealth=(cfg)=>{
    if (!cfg || typeof cfg!=='object') return;
    const enabled=cfg.isEnabled ?? cfg.enabled;
    if (enabled!==undefined) lines.push(`Backup health check: ${enabled?'Enabled':'Disabled'}`);
    let foundCadence=false;
    for (const cadence of cadenceNames) {
      const part=cfg[cadence];
      if (!part || typeof part!=='object') continue;
      const active=part.isEnabled ?? part.enabled;
      if (active!==undefined) {
        foundCadence=true;
        lines.push(`Backup health check ${cadenceLabel(cadence)}: ${active?'Enabled':'Disabled'}`);
      }
    }
    // Retain only non-recurring scalar settings (for example local time).
    for (const [key,value] of Object.entries(cfg)) {
      if (cadenceNames.includes(key.toLowerCase()) || value===undefined || value===null || typeof value==='object') continue;
      if (/^(isEnabled|enabled)$/i.test(key)) continue;
      const nice=key.replace(/([a-z])([A-Z])/g,'$1 $2').replace(/^./,c=>c.toUpperCase());
      lines.push(`Backup health check ${nice}: ${humanValue(value)}`);
    }
  };
  summarizeFull('Synthetic full',advanced.syntheticFulls ?? job?.syntheticFulls);
  summarizeFull('Active full',advanced.activeFulls ?? job?.activeFulls);
  const health=advanced.backupHealth ?? job?.backupHealth;
  summarizeHealth(health);
  const roots=[
    ['Backup mode',advanced.backupModeType ?? job?.backupModeType],
    ['Storage data settings',advanced.storageData || storage.storageData],
    ['Notifications',advanced.notifications || job?.notifications],
    ['VMware settings',advanced.vSphere || advanced.vmware || job?.vSphere],
    ['Storage integration',advanced.storageIntegration || job?.storageIntegration],
    ['Job priority',job?.isHighPriority]
  ].filter(([,v])=>v !== undefined && v !== null);
  lines.push(...roots.flatMap(([label,value])=>safeConfigLines(label,value)));
  lines.push(...maintenanceSettingLines(advanced.fullBackupMaintenance ?? job?.fullBackupMaintenance));
  return [...new Set(lines)];
}
function guestApplicationSettingsHtml(job) {
  const gp=guestProcessingInfo(job);
  if (gp.app !== 'Enabled') return '';
  const lines=guestApplicationSettingLines(job);
  const indexLines=gp.index==='Enabled' ? guestIndexingSettingLines(job) : [];
  const asList=items=>items.length?`<div class="job-config-list">${items.map(line=>{const i=line.indexOf(':');return `<div class="job-config-list-row"><span>${escapeHtml(i>=0?line.slice(0,i):'Setting')}</span><strong>${escapeHtml(i>=0?line.slice(i+1).trim():line)}</strong></div>`}).join('')}</div>`:'';
  const appBody=lines.length ? asList(lines) : '<div class="job-config-footnote">Application-aware processing is enabled, but no additional application-specific settings are reported by VBR.</div>';
  return `<div class="job-config-schedule"><button type="button" class="job-config-collapse" aria-expanded="false" onclick="toggleJobConfigSection(this)"><span class="job-config-chevron">&#9654;</span><span>Application-aware processing details</span></button><div class="job-config-collapse-body" hidden>${appBody}</div></div>${gp.index==='Enabled' ? `<div class="job-config-schedule"><button type="button" class="job-config-collapse" aria-expanded="false" onclick="toggleJobConfigSection(this)"><span class="job-config-chevron">&#9654;</span><span>Guest file system indexing details</span></button><div class="job-config-collapse-body" hidden>${indexLines.length?asList(indexLines):'<div class="job-config-footnote">Indexing is enabled; no additional indexing options were returned.</div>'}</div></div>`:''}`;
}
function jobObjectScopeHtml(job) {
  const includes = job?.virtualMachines?.includes ?? job?.objects?.includes ?? job?.includes;
  const excludes = job?.virtualMachines?.excludes ?? job?.objects?.excludes ?? job?.excludes;
  const countItems = value => {
    if (value === undefined || value === null) return 0;
    if (Array.isArray(value)) return value.length;
    if (typeof value !== 'object') return 1;
    // Exclusion models are often grouped (for example disks, templates and VMs).
    // Count the actual leaf objects without treating scalar properties as objects.
    let total = 0;
    for (const [key, child] of Object.entries(value)) {
      if (child === undefined || child === null || /^(id|uid|href|_links)$/i.test(key)) continue;
      if (Array.isArray(child)) total += child.length;
      else if (typeof child === 'object') total += countItems(child);
    }
    return total || 1;
  };
  const renderRows = lines => `<div class="job-config-list">${lines.map(line=>{const i=line.indexOf(':');return `<div class="job-config-list-row"><span>${escapeHtml(i>=0?line.slice(0,i):'Setting')}</span><strong>${escapeHtml(i>=0?line.slice(i+1).trim():line)}</strong></div>`}).join('')}</div>`;
  const renderGroup = (label, value, isExclude=false) => {
    if (value === undefined || value === null) return '';
    const count = countItems(value);
    let lines = [];
    if (Array.isArray(value)) {
      value.forEach((item, index) => lines.push(...safeConfigLines(`${label.replace(/s$/,'')} ${index+1}`, item)));
    } else if (typeof value === 'object') {
      // Keep the API's grouping (e.g. Disks 1, VM object, templates) visible,
      // while keeping all low-level properties inside one collapsed section.
      lines = safeConfigLines(label, value);
    } else {
      lines = safeConfigLines(label, value);
    }
    if (!lines.length) lines = [`${label}: None configured`];
    return `<div class="job-config-schedule job-config-object-scope"><button type="button" class="job-config-collapse" aria-expanded="false" onclick="toggleJobConfigSection(this)"><span class="job-config-chevron">&#9654;</span><span>${escapeHtml(label)} (${count})</span></button><div class="job-config-collapse-body" hidden>${renderRows(lines)}</div></div>`;
  };
  return `${renderGroup('Included objects', includes)}${renderGroup('Excluded objects', excludes, true)}`;
}

function jobAdvancedSettingsHtml(job) {
  const lines=jobAdvancedSettingLines(job);
  if (!lines.length) return '';
  return `<div class="job-config-schedule"><button type="button" class="job-config-collapse" aria-expanded="false" onclick="toggleJobConfigSection(this)"><span class="job-config-chevron">&#9654;</span><span>Additional backup configuration</span></button><div class="job-config-collapse-body" hidden><div class="job-config-list">${lines.map(line=>{const i=line.indexOf(':');return `<div class="job-config-list-row"><span>${escapeHtml(i>=0?line.slice(0,i):'Setting')}</span><strong>${escapeHtml(i>=0?line.slice(i+1).trim():line)}</strong></div>`}).join('')}</div></div></div>`;
}

function jobBackupProxyInfo(job) {
  if (!job || typeof job !== 'object') return 'Not available';

  const type = String(job.type || job.jobType || '').toLowerCase();
  const isHyperV = type === 'hypervbackup' || type.includes('hyperv');

  const cfg = job.storage?.backupProxies ||
    job.storage?.backupProxy ||
    job.storageOptions?.backupProxies ||
    job.storageOptions?.backupProxy ||
    job.backupProxies ||
    job.proxySettings || {};

  if (isHyperV) {
    // Hyper-V backup configuration selects On-host or Off-host mode.
    // Accept enum/string and boolean representations returned by job export.
    const mode = firstDefined(cfg,[
      'backupMode','mode','proxyMode','type','selectionMode'
    ]) ?? firstDefined(job,[
      'storage.backupProxies.backupMode',
      'storage.backupProxies.mode',
      'storage.backupProxy.backupMode',
      'storageOptions.backupProxies.backupMode',
      'backupMode','proxyMode'
    ]);
    const modeText = String(mode ?? '').toLowerCase().replace(/[_\s]/g,'-');
    if (modeText.includes('off-host') || modeText === 'offhost') return 'Off-host';
    if (modeText.includes('on-host') || modeText === 'onhost') return 'On-host';

    const offHost = firstDefined(cfg,['isOffHost','offHost','useOffHost']) ??
      firstDefined(job,['storage.backupProxies.isOffHost','storage.backupProxy.isOffHost','isOffHost']);
    const onHost = firstDefined(cfg,['isOnHost','onHost','useOnHost']) ??
      firstDefined(job,['storage.backupProxies.isOnHost','storage.backupProxy.isOnHost','isOnHost']);
    if (offHost === true) return 'Off-host';
    if (onHost === true || offHost === false) return 'On-host';

    const automatic = cfg.automaticSelection ?? cfg.autoSelectEnabled ??
      cfg.isAutomatic ?? cfg.useAutomaticSelection;
    if (automatic === true) return 'Automatic (Hyper-V mode not exposed by API)';
    const selected = cfg.proxies ?? cfg.selectedProxies ??
      cfg.backupProxyIds ?? cfg.proxyIds ?? cfg.servers;
    const list = Array.isArray(selected) ? selected : (selected ? [selected] : []);
    if (list.length) {
      const names = list.map(item => {
        if (typeof item === 'string') return resolveInfrastructureServerName(item);
        return item.name || item.proxyName || item.serverName ||
          (item.uniqueId ? resolveInfrastructureServerName(item.uniqueId) : null) ||
          (item.id ? resolveInfrastructureServerName(item.id) : null);
      }).filter(Boolean);
      if (names.length) return `Off-host: ${names.join(', ')}`;
    }
    return 'Not available';
  }

  // VMware and other supported job types.
  const automatic = cfg.automaticSelection ?? cfg.autoSelectEnabled ??
    cfg.isAutomatic ?? cfg.useAutomaticSelection;
  if (automatic === true) return 'Automatic';

  const selected = cfg.proxies ?? cfg.selectedProxies ??
    cfg.backupProxyIds ?? cfg.proxyIds ?? cfg.servers;
  const list = Array.isArray(selected) ? selected : (selected ? [selected] : []);
  if (list.length) {
    const names = list.map(item => {
      if (typeof item === 'string') return resolveInfrastructureServerName(item);
      return item.name || item.proxyName || item.serverName ||
        (item.uniqueId ? resolveInfrastructureServerName(item.uniqueId) : null) ||
        (item.id ? resolveInfrastructureServerName(item.id) : null);
    }).filter(Boolean);
    if (names.length) return names.join(', ');
  }
  if (automatic === false) return 'Fixed selection (server list not exposed by API)';
  return 'Not available';
}

function renderRepos() {
  const list   = items(DATA.repos);
  const mgd    = items(DATA.managed);
  const states = items(DATA.repoStates);
  const sobrExtentLookup = buildSobrExtentLookup(items(DATA.sobr));
  // Build state lookup keyed by repo id
  const stateMap = {};
  states.forEach(s => { if (s.id) stateMap[s.id] = s; });
  // Merge state into each repo object as _state
  const merged = list.map(r => Object.assign({}, r, { _state: stateMap[r.id]||{} }));
  // Object / cloud storage reports a nominal size (often 1 PB), so it is kept out of the capacity totals.
  const isObjRepo = r => /s3|azure|amazon|google|wasabi|ibm|objectstorage|vault|cloud/i.test(String(r.type||''));
  const totals = merged.filter(r=>!isObjRepo(r)).reduce((a,r)=>{const {cap,free}=repoBytes(r);return{cap:a.cap+cap,free:a.free+free};},{cap:0,free:0});
  const objCount = merged.filter(isObjRepo).length;
  const offline = merged.filter(r=>r._state.isOnline===false).length;
  document.getElementById('repos-body').innerHTML = `
    ${errNote('repos')}
    <div class="card-grid">
      <div class="card"><div class="card-label">Total Repos</div><div class="card-value">${merged.length}</div></div>
      <div class="card"><div class="card-label">Total Capacity</div><div class="card-value" style="font-size:16px">${totals.cap>0?fmtBytes(totals.cap):'—'}</div><div class="card-detail">disk &amp; appliance repositories</div></div>
      <div class="card"><div class="card-label">Free Space</div><div class="card-value green" style="font-size:16px">${totals.free>0?fmtBytes(totals.free):'—'}</div><div class="card-detail">${totals.cap>0?Math.round((totals.cap-totals.free)/totals.cap*100)+'% used':''}</div></div>
      ${objCount?`<div class="card"><div class="card-label">Object / Cloud Storage</div><div class="card-value" style="font-size:16px">${objCount}</div><div class="card-detail">not counted in capacity (no fixed size)</div></div>`:''}
      ${offline>0?`<div class="card"><div class="card-label">Offline</div><div class="card-value red">${offline}</div></div>`:''}
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Repositories (${merged.length})</div>
    <table><thead><tr><th>Name</th><th>Type</th><th>SOBR Membership</th><th>Path</th><th>Host / Mount Server</th><th>Online</th><th>Capacity</th><th>Free</th><th>Used %</th><th>Immutable</th></tr></thead>
    <tbody>${merged.map(r=>{
      const st    = r._state||{};
      const {cap,free} = repoBytes(r);
      const p     = pct(cap-free, cap);
      const bc    = p>90?'crit':p>75?'warn':'';
      const repo  = r.repository||{};
      const memberships = sobrExtentLookup[r.id] || sobrExtentLookup[repo.id] || [];
      const membershipHtml = memberships.length
        ? memberships.map(m=>`<span class="badge badge-info" title="${m.tier} Tier">${m.name}</span> <span style="font-size:10px;color:var(--text-dim)">${m.tier}</span>`).join('<br>')
        : '<span class="badge badge-success">Standalone</span>';
      const bkt   = r.bucket||{};
      const path  = repo.path||r.sharePoint||r.path||bkt.bucketName||(bkt.folderName?bkt.bucketName+'/'+bkt.folderName:'')||st.path||'—';
      // Host: prefer states host string, else look up mount server from managed list
      const stHost = typeof st.host==='string' ? st.host : (st.host?.name||st.host?.hostName||null);
      const msWin  = r.mountServer?.windows||{};
      const msLin  = r.mountServer?.linux||{};
      const msId   = msWin.mountServerId||msLin.mountServerId||r.mountServer?.mountServerId;
      const msName = msId ? (mgd.find(m=>m.id===msId)?.name||msId.substring(0,12)+'…') : null;
      const hostStr = stHost||msName||r.hostName||'—';
      const immut  = bkt.immutability?.isEnabled||r.isImmutabilityEnabled||repo.isImmutabilityEnabled||false;
      const online = st.isOnline;
      return `<tr>
        <td>${r.name||'—'}</td>
        <td>${repoTypeName(r.type)}</td>
        <td>${membershipHtml}</td>
        <td style="font-size:11px;max-width:180px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${path}">${path}</td>
        <td style="font-size:11px">${hostStr}</td>
        <td style="text-align:center">${online===false?'<span style="color:var(--red)">✗</span>':online===true?'<span style="color:var(--green)">✔</span>':'<span style="color:var(--text-dim)">—</span>'}</td>
        <td>${isObjRepo(r)?'<span style="color:var(--text-dim)">No fixed size</span>':cap>0?fmtBytes(cap):'—'}</td>
        <td>${isObjRepo(r)?'—':free>0?fmtBytes(free):'—'}</td>
        <td>${!isObjRepo(r)&&cap>0?p+'%':'—'}${!isObjRepo(r)&&cap>0?`<div class="progress-bar-wrap"><div class="progress-bar ${bc}" style="width:${p}%"></div></div>`:''}</td>
        <td>${tick(immut)}</td>
      </tr>`;
    }).join('')||'<tr><td colspan="10" style="text-align:center;color:var(--text-dim)">None found</td></tr>'}
    </tbody></table></div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw repositories JSON (repos + states)</div>
    <div class="raw-panel">${safeJson({repos:list.slice(0,20), states:states.slice(0,20), sobrExtentMembership:sobrExtentLookup})}</div>`;
}

function renderSobr() {
  const list = items(DATA.sobr);
  const repos = items(DATA.repos);
  const states = items(DATA.repoStates);
  const repoById = {};
  const stateById = {};
  repos.forEach(r => { if (r.id) repoById[r.id] = r; });
  states.forEach(st => { if (st.id) stateById[st.id] = st; });

  const esc = v => String(v ?? '—').replace(/[&<>"']/g, c =>
    ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

  const tierStats = (id) => {
    const st = stateById[id] || {};
    const repo = repoById[id] || {};
    const merged = Object.assign({}, repo, {_state:st});
    const {cap,free} = repoBytes(merged);
    const used = cap > 0 ? Math.max(0, cap-free) : 0;
    const utilization = cap > 0 ? pct(used,cap) : null;
    const bc = utilization > 90 ? 'crit' : utilization > 75 ? 'warn' : '';
    return {repo,st,cap,free,used,utilization,bc};
  };

  const renderExtentRows = (sobr, tier, extents) => {
    const rows = (extents || []).map(ext => {
      const id = typeof ext === 'string' ? ext : (ext.id || ext.repositoryId || ext.extentId);
      const repo = repoById[id] || {};
      const state = stateById[id] || {};
      const stat = tierStats(id);
      const name = (typeof ext === 'object' && ext.name) || repo.name || state.name || id || 'Unknown extent';
      const host = state.hostName || state.host?.name || repo.hostName || '—';
      const path = repo.repository?.path || repo.path || state.path || '—';
      const online = state.isOnline;
      const capacityText = stat.cap > 0 ? fmtBytes(stat.cap) : 'Not reported';
      const usedText = stat.cap > 0 ? fmtBytes(stat.used) : 'Not reported';
      const freeText = stat.cap > 0 ? fmtBytes(stat.free) : 'Not reported';
      const utilText = stat.utilization !== null ? `${stat.utilization}%` : 'N/A';
      const utilBar = stat.utilization !== null
        ? `<div class="progress-bar-wrap"><div class="progress-bar ${stat.bc}" style="width:${Math.min(100,stat.utilization)}%"></div></div>`
        : '';
      const placement = tier === 'Performance'
        ? ((sobr.placementPolicy?.settings || []).find(x => x.extentId === id)?.allowedBackups || 'Default')
        : '—';
      return `<tr>
        <td><strong>${esc(name)}</strong><div style="font-size:10px;color:var(--text-dim)">${esc(id || '')}</div></td>
        <td>${esc(host)}</td>
        <td style="font-size:11px;max-width:180px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(path)}">${esc(path)}</td>
        <td>${online===false?'<span style="color:var(--red)">Offline</span>':online===true?'<span style="color:var(--green)">Online</span>':'—'}</td>
        <td>${capacityText}</td><td>${usedText}</td><td>${freeText}</td>
        <td>${utilText}${utilBar}</td><td>${esc(placement)}</td>
      </tr>`;
    }).join('');
    return rows || `<tr><td colspan="9" style="text-align:center;color:var(--text-dim)">No ${tier} extents configured</td></tr>`;
  };

  const renderTier = (sobr, tier, extents, enabled=true) => {
    if (!enabled && (!extents || !extents.length)) return '';
    const safeExtents = extents || [];
    const totals = safeExtents.reduce((a,e) => {
      const id = typeof e === 'string' ? e : (e.id || e.repositoryId || e.extentId);
      const st = tierStats(id);
      a.cap += st.cap; a.used += st.used; a.free += st.free;
      return a;
    }, {cap:0,used:0,free:0});
    const overall = totals.cap > 0 ? pct(totals.used,totals.cap) : null;
    const overallColor = overall > 90 ? 'var(--red)' : overall > 75 ? 'var(--orange)' : 'var(--green)';
    return `<div class="tbl-wrap" style="margin-top:14px">
      <div class="tbl-title">${esc(sobr.name)} – ${tier} Tier (${safeExtents.length} extent${safeExtents.length===1?'':'s'})</div>
      <table><thead><tr><th>Extent</th><th>Host</th><th>Path</th><th>Status</th><th>Capacity</th><th>Used</th><th>Free</th><th>Utilization</th><th>Placement</th></tr></thead>
      <tbody>${renderExtentRows(sobr,tier,safeExtents)}</tbody></table>
      <div style="display:flex;gap:22px;flex-wrap:wrap;padding:12px 14px;font-size:12px">
        <span>Total capacity: <strong>${totals.cap>0?fmtBytes(totals.cap):'N/A'}</strong></span>
        <span>Total used: <strong>${totals.cap>0?fmtBytes(totals.used):'N/A'}</strong></span>
        <span>Total free: <strong>${totals.cap>0?fmtBytes(totals.free):'N/A'}</strong></span>
        <span>Overall utilization: <strong style="color:${overall!==null?overallColor:'var(--text-dim)'}">${overall!==null?overall+'%':'N/A'}</strong></span>
      </div>
    </div>`;
  };

  if (!list.length) {
    document.getElementById('sobr-body').innerHTML =
      `${errNote('sobr')}<div class="empty"><div class="empty-title">No SOBRs found</div></div>`;
    return;
  }

  document.getElementById('sobr-body').innerHTML = `${errNote('sobr')}
    ${list.map(s => {
      const perf = s.performanceTier?.performanceExtents || s.performanceTierExtents || s.extents || [];
      const capacity = s.capacityTier?.extents || [];
      const archive = s.archiveTier?.extentId ? [{id:s.archiveTier.extentId}] : [];
      const policy = s.placementPolicy || {};
      const settings = policy.settings || [];
      const capacityEnabled = !!s.capacityTier?.isEnabled;
      const archiveEnabled = !!s.archiveTier?.isEnabled;
      const settingsHtml = `<div class="card-grid" style="margin-top:12px">
        <div class="card"><div class="card-label">Placement Policy</div><div class="card-value" style="font-size:15px">${esc(policy.type || s.policyType || '—')}</div></div>
        <div class="card"><div class="card-label">Strict Placement</div><div class="card-value" style="font-size:15px">${tick(!!policy.enforceStrictPlacementPolicy)}</div></div>
        <div class="card"><div class="card-label">Capacity Tier</div><div class="card-value" style="font-size:15px">${tick(capacityEnabled)}</div><div style="font-size:10px;color:var(--text-dim)">Copy: ${tick(!!s.capacityTier?.copyPolicyEnabled)} &nbsp; Move: ${tick(!!s.capacityTier?.movePolicyEnabled)}</div></div>
        <div class="card"><div class="card-label">Archive Tier</div><div class="card-value" style="font-size:15px">${tick(archiveEnabled)}</div><div style="font-size:10px;color:var(--text-dim)">Copy: ${tick(!!s.archiveTier?.copyPolicyEnabled)} &nbsp; Move: ${tick(!!s.archiveTier?.movePolicyEnabled)} &nbsp; Encrypted: ${tick(!!(s.archiveTier?.encryption?.isEnabled ?? s.archiveTier?.encryption))}</div></div>
        <div class="card"><div class="card-label">Operational Restore Period</div><div class="card-value" style="font-size:15px">${s.capacityTier?.operationalRestorePeriodDays ?? '—'} days</div></div>
        <div class="card"><div class="card-label">Archive Period</div><div class="card-value" style="font-size:15px">${s.archiveTier?.archivePeriodDays ?? '—'} days</div></div>
      </div>
      ${settings.length?`<div class="tbl-wrap" style="margin-top:12px"><div class="tbl-title">Placement Settings</div><table><thead><tr><th>Extent</th><th>Allowed Backups</th></tr></thead><tbody>${settings.map(x=>`<tr><td>${esc(x.name || x.extentId)}</td><td>${esc(x.allowedBackups || '—')}</td></tr>`).join('')}</tbody></table></div>`:''}`;
      return `<div class="card" style="margin-bottom:18px">
        <div style="display:flex;justify-content:space-between;gap:12px;align-items:flex-start;flex-wrap:wrap">
          <div><div style="font-size:17px;font-weight:700">${esc(s.name)}</div><div style="font-size:11px;color:var(--text-dim)">${esc(s.description || '')}</div></div>
          <span class="badge badge-info">${perf.length} Performance extent${perf.length===1?'':'s'}</span>
        </div>
        ${settingsHtml}
        ${renderTier(s,'Performance',perf,true)}
        ${capacityEnabled?renderTier(s,'Capacity',capacity,true):''}
        ${archiveEnabled?renderTier(s,'Archive',archive,true):''}
      </div>`;
    }).join('')}
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw SOBR, repository and state JSON</div>
    <div class="raw-panel">${safeJson({sobrs:list, repositories:repos, states})}</div>`;
}


function renderManaged() {
  const list = items(DATA.managed);
  const byType = {};
  list.forEach(s=>{const t=s.type||'Unknown'; byType[t]=(byType[t]||0)+1;});
  document.getElementById('managed-body').innerHTML = `
    ${errNote('managed')}
    <div class="card-grid">${Object.entries(byType).map(([t,c])=>`<div class="card"><div class="card-label">${escapeHtml(niceName(t))}</div><div class="card-value">${c}</div></div>`).join('')}</div>
    <div class="tbl-wrap"><div class="tbl-title">Managed Servers (${list.length})</div>
    <table><thead><tr><th>Name</th><th>Type</th><th>Description</th><th>OS / Platform</th><th>Roles</th></tr></thead>
    <tbody>${list.map(s=>{
      const roles = [];
      if (s.isBackupServer)       roles.push('Backup Server');
      if (s.isDefaultMountServer) roles.push('Mount Server');
      if (s.maxTaskCount > 0)     roles.push('Proxy (' + s.maxTaskCount + 't)');
      const rolesStr = roles.length ? roles.join(', ') : '—';
      const osStr    = s.viHostType||s.osType||s.platform||'—';
      return `<tr>
        <td>${s.name||'—'}</td>
        <td>${escapeHtml(niceName(s.type))}</td>
        <td style="font-size:11px">${s.description||'—'}</td>
        <td>${osStr==='—'?'—':escapeHtml(niceName(osStr))}</td>
        <td style="font-size:11px">${rolesStr}</td>
      </tr>`;
    }).join('')||'<tr><td colspan="5" style="text-align:center;color:var(--text-dim)">None found</td></tr>'}
    </tbody></table></div>`;
}


function renderWan() {
  // GET /api/v1/backupInfrastructure/wanAccelerators — the menu item only appears when at least one is configured.
  const esc = v => escapeHtml(v ?? "—");
  const response = DATA.wanAccelerators;
  const body = document.getElementById('wan-body');
  const list = response && !response._error ? items(response) : [];
  const nav = document.getElementById('nav-wan');
  if (nav) nav.style.display = list.length ? '' : 'none';
  if (!list.length) { body.innerHTML = '<div class="empty" style="padding:12px 16px"><div>No WAN accelerators configured</div></div>'; return; }
  const hostName = id => { const m = items(DATA.managed).find(x => x.id === id); return m ? (m.name || m.hostName) : ''; };
  const cacheGB = w => { const c = w.cache || {}; const n = Number(c.cacheSize); if (!isFinite(n) || n <= 0) return null; const u = String(c.cacheSizeUnit || 'GB').toUpperCase(); return u.startsWith('T') ? n * 1024 : u.startsWith('M') ? n / 1024 : n; };
  const totalCache = list.reduce((n, w) => n + (cacheGB(w) || 0), 0);
  const hb = list.filter(w => w.server?.highBandwidthModeEnabled === true).length;
  body.innerHTML = `
    <div class="card-grid">
      <div class="card"><div class="card-label">WAN Accelerators</div><div class="card-value">${list.length}</div></div>
      <div class="card"><div class="card-label">Total Cache</div><div class="card-value" style="font-size:16px">${totalCache ? fmtBytes(totalCache * 1024 ** 3) : '—'}</div><div class="card-detail">global cache across all accelerators</div></div>
      <div class="card"><div class="card-label">High Bandwidth Mode</div><div class="card-value" style="font-size:16px">${hb} of ${list.length}</div><div class="card-detail">for links faster than about 100 Mbit/s</div></div>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">WAN Accelerator Servers (${list.length})</div>
    <table><thead><tr><th>Name</th><th>Server</th><th>Description</th><th style="text-align:right">Traffic port</th><th style="text-align:right">Streams</th><th style="text-align:center">High bandwidth</th><th>Cache folder</th><th style="text-align:right">Cache size</th></tr></thead>
    <tbody>${list.map(w => { const sv = w.server || {}, c = w.cache || {}; const g = cacheGB(w); return `<tr>
      <td><strong>${esc(w.name || '—')}</strong></td><td>${esc(hostName(sv.hostId) || '—')}</td><td>${esc(sv.description || w.description || '—')}</td>
      <td style="text-align:right">${esc(sv.trafficPort ?? '—')}</td><td style="text-align:right">${esc(sv.streamsCount ?? '—')}</td>
      <td style="text-align:center">${sv.highBandwidthModeEnabled === true ? tick(true) : sv.highBandwidthModeEnabled === false ? tick(false) : '—'}</td>
      <td style="font-family:'JetBrains Mono',monospace;font-size:11px">${esc(c.cacheFolder || '—')}</td><td style="text-align:right">${g ? fmtBytes(g * 1024 ** 3) : '—'}</td></tr>`; }).join('')}</tbody></table></div>`;
}

function renderWorkload() {
  const bkObjs = items(DATA.backupObjects);
  const managed = items(DATA.managed);
  const nasData = items(DATA.inventoryUnstructured);
  const nasStats = items(DATA.inventoryUnstructuredStats);
  const entraData = items(DATA.inventoryEntra);
  const jobInventory = items(DATA.jobInventory);

  const uniqueCount = (rows, keyFn) => {
    const keys = new Set();
    rows.forEach(row => {
      const key = keyFn(row);
      if (key !== undefined && key !== null && String(key).trim() !== '') keys.add(String(key).toLowerCase());
    });
    return keys.size;
  };
  const platformRows = pattern => bkObjs.filter(o => pattern.test(o.platformName || ''));
  const vmwareRows = platformRows(/^(vmware|vi|vsphere)$/i);
  const hypervRows = platformRows(/^(hyperv|hv)$/i);
  const physicalRows = platformRows(/^(windowsphysical|linuxphysical|linuxphysicalppc)$/i);
  const proxmoxRows = platformRows(/^proxmox$/i);
  const nutanixRows = platformRows(/^nutanix$/i);

  const viProtected = uniqueCount(vmwareRows, o => o.objectId || o.name);
  const hvProtected = uniqueCount(hypervRows, o => o.objectId || o.name);
  const phyProtected = uniqueCount(physicalRows, o => o.computerId || o.name || o.id);
  const pxProtected = uniqueCount(proxmoxRows, o => o.objectId || o.name);
  const nxProtected = uniqueCount(nutanixRows, o => o.objectId || o.name);

  // These are infrastructure-server counts, not VM totals.
  const vCenterCount = uniqueCount(
    items(DATA.inventoryVmware).filter(o => /vcenterserver/i.test(o.type || '')),
    o => o.objectId || o.name || o.hostName
  );
  const hypervHostCount = uniqueCount(
    managed.filter(o => /^HvServer$/i.test(o.type || '')),
    o => o.id || o.name
  );

  // NAS protection is established from FileBackup job scope (fileServerId) and
  // the backup-object path. A child directory under a share is a valid match.
  const fileBackupJobs = jobInventory.filter(j => /^FileBackup$/i.test(j.type || ''));
  const fileServerIdsInJobs = new Set();
  const fileBackupPaths = [];
  fileBackupJobs.forEach(job => (job.objects || []).forEach(obj => {
    if (obj.fileServerId) fileServerIdsInJobs.add(String(obj.fileServerId).toLowerCase());
    if (obj.path) fileBackupPaths.push(String(obj.path).replace(/[\\/]+$/, '').toLowerCase());
  }));
  let nasHidden = 0, nasShown = 0, nasStale = 0;
  const nasHasCounts = nasStats.some(x => x.filesCount != null);
  const nasRows = (nasStats.length ? nasStats : nasData).map(share => {
    const shareId = String(share.id || '').toLowerCase();
    const sharePath = String(share.path || share.name || '').replace(/[\\/]+$/, '').toLowerCase();
    const includedByJob = (shareId && fileServerIdsInJobs.has(shareId)) ||
      (sharePath && fileBackupPaths.some(p => p === sharePath || p.startsWith(sharePath + '\\') || p.startsWith(sharePath + '/')));
    const backupObjectMatch = bkObjs.some(o => {
      if (!/^UnstructuredData$/i.test(o.platformName || '')) return false;
      const objectPath = String(o.name || o.path || '').replace(/[\\/]+$/, '').toLowerCase();
      return objectPath && sharePath && (objectPath === sharePath || objectPath.startsWith(sharePath + '\\') || objectPath.startsWith(sharePath + '/'));
    });
    const protectedShare = includedByJob || backupObjectMatch;
    if (!protectedShare) { nasHidden++; return ''; }   // unprotected shares are counted, not named
    nasShown++;
    const lastBk = share.lastBackupUtc ? new Date(share.lastBackupUtc) : null;
    const ageDays = lastBk && !isNaN(lastBk) ? Math.floor((Date.now() - lastBk) / 86400000) : null;
    const stale = ageDays != null && ageDays > 7;
    if (stale) nasStale++;
    const proto = /smb/i.test(share.type || '') ? 'SMB' : /nfs/i.test(share.type || '') ? 'NFS' : /filer|nas/i.test(share.type || '') ? 'NAS filer' : (share.type || '—');
    const size = share.totalSizeBytes != null ? fmtBytes(Number(share.totalSizeBytes)) : '—';
    const sizeHint = share.sizeSource === 'lastBackupTask' ? 'Data processed by the latest backup' : share.browseStatus === 'Success' ? 'Counted by full share scan' : '';
    const status = stale
      ? `<span class="badge badge-warn">Protected · no backup for ${ageDays} days</span>`
      : '<span class="badge badge-success">Protected</span>';
    return `<tr>
      <td style="font-weight:600">${escapeHtml(share.name || share.path || '—')}</td>
      <td>${escapeHtml(proto)}</td>
      <td title="${escapeHtml(sizeHint)}">${size}</td>
      ${nasHasCounts ? `<td>${share.filesCount != null ? Number(share.filesCount).toLocaleString() : '—'}</td><td>${share.foldersCount != null ? Number(share.foldersCount).toLocaleString() : '—'}</td>` : ''}
      <td>${lastBk && !isNaN(lastBk) ? `${escapeHtml(fmtDate(share.lastBackupUtc))}<div style="font-size:10px;color:var(--text-dim)">${ageDays === 0 ? 'today' : ageDays === 1 ? 'yesterday' : ageDays + ' days ago'}</div>` : '<span style="color:var(--text-dim)">—</span>'}</td>
      <td>${status}</td>
    </tr>`;
  }).join('') || `<tr><td colspan="7" style="text-align:center;color:var(--text-dim)">${nasHidden ? 'No protected file shares' : 'No file shares are added to VBR'}</td></tr>`;
  const nasTotal = nasShown + nasHidden;
  const chip = (txt, col) => `<span style="display:inline-block;padding:3px 10px;border-radius:12px;font-size:11px;font-weight:600;background:var(--panel);border:1px solid var(--border);color:${col};margin-right:6px">${txt}</span>`;

  const infraTypes = {};
  managed.forEach(m => {
    const type = m.type === 'ViHost' && m.viHostType ? `VMware ${m.viHostType}` : (m.type || 'Other');
    infraTypes[type] = (infraTypes[type] || 0) + 1;
  });
  const VMP = vmProtectionStatus();
  const vmSum = p => VMP.summary.find(x => x.platform === p);
  const covBar = (p) => {
    const c = p >= 95 ? 'var(--green)' : p >= 70 ? 'var(--orange)' : 'var(--red)';
    return `<div style="display:flex;align-items:center;gap:8px"><div style="flex:1;min-width:70px;height:6px;border-radius:3px;background:var(--border)"><div style="width:${p}%;height:6px;border-radius:3px;background:${c}"></div></div><span style="font-weight:600;color:${c};min-width:44px;text-align:right">${p}%</span></div>`;
  };
  const vmTable = VMP.all.length ? `
    <div class="tbl-wrap" style="margin-bottom:16px"><div class="tbl-title">Workload Protection Coverage</div>
      <table><thead><tr><th>Workload</th><th>In inventory</th><th>Protected</th><th>Not protected</th><th>…of which running</th><th style="min-width:160px">Coverage</th></tr></thead>
      <tbody>${VMP.all.map(x => {
        const pct = x.total ? Math.round(x.protectedCount / x.total * 1000) / 10 : 0;
        const how = [x.backup ? `${x.backup} backup` : '', x.replicaOnly ? `${x.replicaOnly} replica` : '', x.agent ? `${x.agent} agent in guest` : ''].filter(Boolean).join(' · ');
        return `<tr><td style="font-weight:600">${escapeHtml(x.label)}</td><td>${x.total}</td>
          <td><span style="color:var(--green);font-weight:600">${x.protectedCount}</span>${how && how !== `${x.backup} backup` ? `<div style="font-size:10px;color:var(--text-dim)">${how}</div>` : ''}</td>
          <td style="color:${x.unprotected.length ? 'var(--orange)' : 'var(--text-dim)'};font-weight:600">${x.unprotected.length}</td>
          <td>${x.unprotectedOn == null ? '<span style="color:var(--text-dim)">—</span>' : `<span style="color:${x.unprotectedOn ? 'var(--red)' : 'var(--text-dim)'};font-weight:600">${x.unprotectedOn}</span>`}</td>
          <td>${covBar(pct)}</td></tr>`; }).join('')}</tbody></table>
      <div style="padding:8px 10px;color:var(--text-dim);font-size:10px;line-height:1.6">${VMP.available ? `VMs are read from the VBR inventory of ${escapeHtml((DATA.vmInventory.roots || []).join(', '))}. A VM counts as protected when it has a backup, a replica, or a Veeam Agent backup of its guest OS (matched by name). Templates${VMP.replicaTargets ? ` and ${VMP.replicaTargets} replica VM(s)` : ''} are not counted. "Running" highlights unprotected VMs that are powered on — usually the ones to review first.` : 'VM inventory was not available in this data (the VBR inventory may be empty or not readable by this account).'} Physical computers are those discovered by agent protection groups; file shares are those added to VBR.${VMP.errors.length ? ' Could not list: ' + escapeHtml(VMP.errors.join('; ')) : ''}</div>
    </div>` : '';
  const metricCard = (label, value, note='') => `
    <div class="tbl-wrap">
      <div class="tbl-title">${label}</div>
      <div style="padding:14px 16px;display:flex;align-items:baseline;gap:10px">
        <span style="font-size:27px;font-weight:700;color:var(--text)">${value}</span>
        ${note ? `<span style="font-size:11px;color:var(--text-dim)">${note}</span>` : ''}
      </div>
    </div>`;

  document.getElementById('workload-body').innerHTML = `
    ${errNote('inventoryVmware')}${errNote('inventoryUnstructured')}${errNote('inventoryEntra')}
    <div style="display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px;margin-bottom:16px">
      ${metricCard('VMware Protected VMs', vmSum('VMware') ? vmSum('VMware').protectedCount : viProtected, vmSum('VMware') ? `of ${vmSum('VMware').total} VMs protected · ${vmSum('VMware').unprotected.length} not protected` : `${vCenterCount} managed vCenter`)}
      ${metricCard('Hyper-V Protected VMs', vmSum('HyperV') ? vmSum('HyperV').protectedCount : hvProtected, vmSum('HyperV') ? `of ${vmSum('HyperV').total} VMs protected · ${vmSum('HyperV').unprotected.length} not protected` : `${hypervHostCount} managed Hyper-V host`)}
      ${metricCard('Physical Protected Servers', phyProtected, (VMP.others.find(x => x.platform === 'Physical') ? `${VMP.others.find(x => x.platform === 'Physical').unprotected.length} discovered computer(s) not protected` : 'Unique protected computers'))}
      ${metricCard('Microsoft Entra ID Tenants', entraData.length, 'Discovered tenant inventory')}
      ${metricCard('Proxmox VE Protected Objects', pxProtected, 'Backup-object inventory')}
      ${metricCard('Nutanix AHV Protected Objects', nxProtected, 'Backup-object inventory')}
    </div>
    ${vmTable}
    <div class="tbl-wrap" style="margin-bottom:16px">
      <div class="tbl-title">Managed Infrastructure Inventory</div>
      <table><thead><tr><th>Infrastructure Type</th><th style="width:150px">Managed Records</th></tr></thead>
      <tbody>${Object.entries(infraTypes).sort((a,b)=>a[0].localeCompare(b[0])).map(([name,count])=>`<tr><td>${escapeHtml(({ HvServer: 'Hyper-V host', HvCluster: 'Hyper-V cluster', Scvmm: 'SCVMM server', 'VMware VC': 'VMware vCenter Server', 'VMware ESXi': 'VMware ESXi host', WindowsHost: 'Windows server', LinuxHost: 'Linux server', SmbServer: 'SMB server', NfsServer: 'NFS server' })[name] || name)}</td><td>${count}</td></tr>`).join('') || '<tr><td colspan="2">No managed infrastructure records returned</td></tr>'}</tbody></table>
      <div style="padding:8px 10px;color:var(--text-dim);font-size:10px">Managed server counts represent infrastructure connections. They are not totals of discovered VMs or physical computers.</div>
    </div>
    <div class="tbl-wrap" style="margin-bottom:16px"><div class="tbl-title">File Shares (NAS)</div>
      ${nasTotal ? `<div style="padding:10px 10px 4px">${chip(`${nasTotal} file share${nasTotal === 1 ? '' : 's'}`, 'var(--text)')}${chip(`${nasShown} protected`, 'var(--green)')}${nasHidden ? chip(`${nasHidden} not in any backup job`, 'var(--orange)') : ''}${nasStale ? chip(`${nasStale} with no backup in 7+ days`, 'var(--orange)') : ''}</div>` : ''}
      <table><thead><tr><th>File share</th><th>Protocol</th><th>Data size</th>${nasHasCounts ? '<th>Files</th><th>Folders</th>' : ''}<th>Last backup</th><th>Status</th></tr></thead>
      <tbody>${nasRows}</tbody></table>
      ${nasStats.some(x => x.sizeSource === 'lastBackupTask') ? '<div style="padding:8px 10px;color:var(--text-dim);font-size:10px">Data size = what the latest backup processed (from VBR). For file and folder counts, start VeeamScope with <code>-BrowseNasShares</code>.</div>' : ''}
    </div>
    <div style="padding:9px 11px;border-left:3px solid var(--accent);background:var(--panel);color:var(--text-dim);font-size:10px">
      ${VMP.available ? 'Protected counts include backups, replicas and Veeam Agent backups of the guest OS. VM totals come from the VBR inventory of the connected vCenter and Hyper-V servers.' : 'Protected counts represent unique objects returned by the backup-object API. The full VM inventory was not available to compare them with.'}
    </div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw inventory JSON</div>
    <div class="raw-panel">${safeJson({inventoryVmware:DATA.inventoryVmware,managed:DATA.managed,inventoryUnstructured:DATA.inventoryUnstructured,inventoryUnstructuredStats:DATA.inventoryUnstructuredStats,inventoryEntra:DATA.inventoryEntra,jobInventory:DATA.jobInventory,backupObjects:DATA.backupObjects})}</div>`;
}

function renderJobs() {
  const list    = derivedJobs();
  const allSess = items(DATA.sessions);
  const bkObjs  = items(DATA.backupObjects);
  const fromApi    = items(DATA.jobs).length > 0;
  const fromStates = !fromApi && items(DATA.jobStates).length > 0;
  document.getElementById('badge-jobs').textContent = list.length;
  const byType={};
  list.forEach(j=>{const t=j.type||j.sessionType||'Unknown'; byType[t]=(byType[t]||0)+1;});
  const types   = [...new Set(list.map(j=>j.type||j.sessionType||'Unknown'))].sort();
  const results = [...new Set(list.map(j=>strVal(j.lastResult)||'—'))].sort();
  const fS = 'background:var(--bg);border:1px solid var(--border);color:var(--text);font-family:inherit;font-size:12px;padding:5px 8px;border-radius:3px;outline:none';
  document.getElementById('jobs-body').innerHTML = `
    ${!fromApi && !fromStates ? '<div class="api-note"><strong>Note:</strong> Job settings were not available — jobs are derived from session history.</div>' : ''}
    <div class="card-grid">
      <div class="card"><div class="card-label">Unique Jobs</div><div class="card-value">${list.length}</div></div>
      <div class="card"><div class="card-label">Protected Objects</div><div class="card-value">${uniqueObjectCount(bkObjs)}</div>${uniqueObjectCount(bkObjs)<bkObjs.length?`<div class="card-detail">unique; ${bkObjs.length} backup entries</div>`:''}</div>
      ${Object.entries(byType).map(([t,c])=>`<div class="card" title="${escapeHtml(t)}"><div class="card-label">${escapeHtml(jobTypeLabel(t))}</div><div class="card-value">${c}</div></div>`).join('')}
    </div>
    <div style="display:flex;gap:8px;margin-bottom:10px;align-items:center;flex-wrap:wrap">
      <input id="jf-name" placeholder="Filter by name…" style="${fS};width:200px" oninput="filterJobsTable()">
      <select id="jf-type" onchange="filterJobsTable()" style="${fS}">
        <option value="">All Types</option>${types.map(t=>`<option value="${t}">${escapeHtml(jobTypeLabel(t))}</option>`).join('')}
      </select>
      <select id="jf-result" onchange="filterJobsTable()" style="${fS}">
        <option value="">All Results</option>${results.map(r=>`<option value="${r}">${r}</option>`).join('')}
      </select>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Jobs (${list.length}) — click ▶ to see job configuration and session history</div>
    <table id="jobs-table"><thead><tr><th style="width:24px" data-nosort></th><th>Name</th><th>Type</th><th>Repository</th><th>Last Result</th><th>Last Run</th><th>Duration</th><th>Processed</th><th>Transferred</th></tr></thead>
    <tbody>${list.map(j=>{
      const cfg      = jobConfigRecord(j);
      const jid      = j.id||j.jobId||j.name||'';
      const baseName = j.name||cfg.name||'';
      const jobSess  = allSess.filter(s => {
        const sid=String(s.jobId||s.jobUid||'').toLowerCase();
        const sname=String(s.jobName||s.name||'').replace(/\s*\((Incremental|Full|Synthetic Full|Transform)\)\s*$/i,'').trim().toLowerCase();
        return (sid && sid===String(jid).toLowerCase()) ||
          (sname && sname===String(baseName).toLowerCase());
      }).sort((a,b)=>new Date(b.creationTime||b.startTime||0)-new Date(a.creationTime||a.startTime||0)).slice(0,5);
      const tsMap    = buildTaskSessionMap();
      const lastSess = jobSess[0] || null;
      const lastStart= lastSess ? new Date(lastSess.creationTime||lastSess.startTime) : null;
      const lastEnd  = lastSess?.endTime ? new Date(lastSess.endTime) : null;
      const lastDur  = lastEnd && lastStart && !isNaN(lastStart) ? Math.round((lastEnd-lastStart)/60000)+'m' : '—';
      const tm       = lastSess ? tsMap[lastSess.id] : null;
      const lastProc = tm?.proc > 0 ? fmtBytes(tm.proc) : (lastSess?.progress?.processedSize ? fmtBytes(lastSess.progress.processedSize) : 'Not reported');
      const lastXfer = tm?.xfer > 0 ? fmtBytes(tm.xfer) : (lastSess?.progress?.transferredSize ? fmtBytes(lastSess.progress.transferredSize) : 'Not reported');
      const lastSpeed= tm?.rate ? String(tm.rate) : (lastSess?.progress?.processingRate ? String(lastSess.progress.processingRate) : 'Not reported');
      const lastBn   = tm?.topBn || lastSess?.progress?.bottleneck || 'Not reported';
      const sessRows = jobSess.map(s=>{
        const start = new Date(s.creationTime||s.startTime);
        const end   = s.endTime ? new Date(s.endTime) : null;
        const dur   = end && !isNaN(start) ? Math.round((end-start)/60000)+'m' : '—';
        const res   = s.result||s.state;
        const stm   = tsMap[s.id];
        const sProc = stm?.proc > 0 ? fmtBytes(stm.proc) : (s.progress?.processedSize ? fmtBytes(s.progress.processedSize) : 'Not reported');
        const sXfer = stm?.xfer > 0 ? fmtBytes(stm.xfer) : (s.progress?.transferredSize ? fmtBytes(s.progress.transferredSize) : 'Not reported');
        const sBn   = stm?.topBn || s.progress?.bottleneck || 'Not reported';
        return `<tr style="background:transparent!important">
          <td colspan="2" style="font-size:11px;color:var(--text-dim);padding:4px 8px">${fmtDate(s.creationTime||s.startTime)}</td>
          <td style="font-size:11px;color:var(--text-dim);padding:4px 8px">${fmtDate(s.endTime)}</td>
          <td style="padding:4px 8px;font-size:11px">${dur}</td>
          <td style="padding:4px 8px;font-size:11px">${sProc}</td>
          <td style="padding:4px 8px;font-size:11px">${sXfer}</td>
          <td colspan="2" style="padding:4px 8px"><span class="${resultCls(res)}">${strVal(res)||'—'}</span> </td>
        </tr>`;
      }).join('') || `<tr style="background:transparent!important"><td colspan="9" style="font-size:11px;color:var(--text-dim);padding:6px 16px">No session history in fetched data</td></tr>`;
      return `<tr class="job-main-row" data-name="${(j.name||'').toLowerCase()}" data-type="${j.type||j.sessionType||''}" data-result="${strVal(j.lastResult)||''}" data-lastsess="${lastSess?.id||''}">
        <td><button class="exp-btn" onclick="toggleJobRow(this)" title="Show job configuration and session history">▶</button></td>
        <td>${j.name||'—'}</td>
        <td title="${escapeHtml(j.type||j.jobType||j.sessionType||cfg.type||'')}">${escapeHtml(jobTypeLabel(j.type||j.jobType||j.sessionType||cfg.type))}</td>
        <td style="font-size:11px;color:var(--text-dim)">${escapeHtml(j.repoName||findRepositoryName(cfg)||'Not reported')}</td>
        <td>${(()=>{let r=strVal(j.lastResult);if(!r||/^none$/i.test(r)){const sr=strVal(lastSess?.result);const pj=(DATA.sessionSummary?.perJob||[]).find(e=>String(e.name||'').toLowerCase()===String(j.name||'').toLowerCase());r=(sr&&!/^none$/i.test(sr)?sr:'')||(pj&&pj.lastResult&&!/^none$/i.test(pj.lastResult)?pj.lastResult:'')||r||strVal(lastSess?.state);}return `<span class="${resultCls(r)}">${r||'—'}</span>`;})()}</td>
        <td>${fmtDate(j.lastRun||lastSess?.endTime||lastSess?.creationTime||lastSess?.startTime)}</td>
        <td class="jm-dur" style="font-size:11px">${lastDur}</td>
        <td class="jm-proc" style="font-size:11px">${lastProc}</td>
        <td class="jm-xfr" style="font-size:11px">${lastXfer}</td>
      </tr>
      <tr class="job-exp-row" style="display:none">
        <td colspan="9" style="padding:0">
          <div style="padding:8px 16px 10px 40px">
            ${renderInlineJobConfig(j)}
            <div class="job-config-heading" style="margin-top:12px">Recent session history (up to 5; showing ${jobSess.length})</div>
            <table style="width:100%">
              <thead><tr><th colspan="2">Start</th><th>End</th><th>Dur</th><th>Processed</th><th>Transferred</th><th colspan="2">Result</th></tr></thead>
              <tbody>${sessRows}</tbody>
            </table>
          </div>
        </td>
      </tr>`;
    }).join('')||'<tr><td colspan="9" style="text-align:center;color:var(--text-dim)">No sessions found</td></tr>'}
    </tbody></table></div>
    ${bkObjs.length ? `
    <div class="tbl-wrap" style="margin-top:8px">
      <div class="tbl-title">Protected Objects (${uniqueObjectCount(bkObjs)}${uniqueObjectCount(bkObjs)<bkObjs.length?` unique · ${bkObjs.length} backup entries`:''}) <span style="font-size:10px;font-weight:normal;color:var(--text-dim)">— click ▶ to show the latest 5 restore points</span></div>
      <table id="bkobj-table"><thead><tr><th style="width:24px" data-nosort></th><th>Name</th><th>Type</th><th>Platform</th><th>Restore Points</th><th>Path</th></tr></thead>
      <tbody>${bkObjs.map((o,i)=>`
        <tr>
          <td><button class="exp-btn" data-object-id="${escapeHtml(o.id||'')}" onclick="toggleObjRow(this,'rp-${i}',this.dataset.objectId)" title="Show the latest 5 restore points">▶</button></td>
          <td>${escapeHtml(o.name||'—')}</td>
          <td>${escapeHtml(o.type||o.viType||'—')}</td>
          <td>${escapeHtml(platformLabel(o.platformName))}</td>
          <td>${escapeHtml(o.restorePointsCount??'—')}</td>
          <td style="font-size:11px;color:var(--text-dim);max-width:200px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${escapeHtml(o.path||'')}">${escapeHtml(o.path||o.objectId||'—')}</td>
        </tr>
        <tr class="job-exp-row" style="display:none">
          <td colspan="6" style="padding:0">
            <div style="padding:8px 16px 10px 40px" id="rp-${i}">
              <span style="color:var(--text-dim);font-size:11px">Click ▶ to load restore points</span>
            </div>
          </td>
        </tr>`).join('')}
      </tbody></table>
    </div>` : ''}
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw job states JSON (/api/v1/jobs/states)</div>
    <div class="raw-panel">${safeJson(DATA.jobStates)}</div>`;
}
function jobConfigRecord(job) {
  const candidates = [
    ...items(DATA.jobStates), ...items(DATA.jobs), ...items(DATA.jobTypeSupplement),
    ...items(DATA.jobInventory), ...items(DATA.jobExports), ...items(DATA.jobDetails)
  ];
  const id = String(job?.id || job?.jobId || '').toLowerCase();
  const name = String(job?.name || '').toLowerCase();
  const matches = candidates.filter(x => {
    const xid = String(x?.id || x?.jobId || '').toLowerCase();
    return (id && xid && xid === id) ||
      (name && String(x?.name || x?.jobName || '').toLowerCase() === name);
  });
  const deepMerge = (base, extra) => {
    if (!extra || typeof extra !== 'object' || Array.isArray(extra)) return extra === undefined ? base : extra;
    const out = (base && typeof base === 'object' && !Array.isArray(base)) ? {...base} : {};
    Object.entries(extra).forEach(([k,v]) => {
      out[k] = (v && typeof v === 'object' && !Array.isArray(v))
        ? deepMerge(out[k], v) : (v !== undefined ? v : out[k]);
    });
    return out;
  };
  return matches.reduce((acc, item) => deepMerge(acc, item), job || {});
}
function configPick(obj, paths) {
  for (const path of paths) {
    let v = obj;
    for (const part of path.split('.')) v = v && typeof v === 'object' ? v[part] : undefined;
    if (v !== undefined && v !== null && v !== '') return v;
  }
  return undefined;
}
function humanValue(v) {
  if (v === undefined || v === null || v === '') return 'Not available';
  if (typeof v === 'boolean') return v ? 'Enabled' : 'Disabled';
  if (Array.isArray(v)) return v.length ? v.map(humanValue).join(', ') : 'None';
  if (typeof v === 'object') return Object.entries(v).map(([k,x]) => `${k}: ${humanValue(x)}`).join(' · ');
  return String(v);
}
function scheduleSummary(raw) {
  if (!raw) return 'No schedule configuration returned by the job detail endpoint';
  if (typeof raw === 'string') { try { raw = JSON.parse(raw); } catch { return escapeHtml(raw); } }
  if (typeof raw !== 'object') return escapeHtml(String(raw));
  const automatic = raw.runAutomatically ?? raw.scheduleOptions?.runAutomatically ?? raw.schedule?.runAutomatically;
  const scheduleDisabled = automatic === false || raw.isEnabled === false || raw.isDisabled === true ||
    raw.scheduleOptions?.isEnabled === false || raw.scheduleOptions?.isDisabled === true;
  if (scheduleDisabled) return '<div><b>Automatic schedule:</b> <span style="color:var(--red);font-weight:700">Disabled</span></div>';

  const out=[];
  if (automatic === true) out.push('<div><b>Automatic schedule:</b> Enabled</div>');
  const time = raw.localTime || raw.daily?.localTime || raw.weekly?.localTime || raw.monthly?.localTime;
  if (time) out.push(`<div><b>Run time:</b> ${escapeHtml(time)}</div>`);

  // Display only enabled schedule modes. Disabled modes remain a concise status line;
  // stale day/month selectors under disabled modes are intentionally suppressed.
  const daily=raw.daily;
  if (daily) {
    const on=daily.isEnabled ?? daily.enabled;
    if (on!==false) out.push(`<div><b>Daily:</b> Enabled${time?` · ${escapeHtml(time)}`:''}</div>`);
    else if (on===false) out.push('<div><b>Daily:</b> Disabled</div>');
  }
  const weekly=raw.weekly;
  if (weekly) {
    const on=weekly.isEnabled ?? weekly.enabled;
    if (on!==false) out.push('<div><b>Weekly:</b> Enabled</div>');
    else if (on===false) out.push('<div><b>Weekly:</b> Disabled</div>');
  }
  const monthly=raw.monthly;
  if (monthly) {
    const on=monthly.isEnabled ?? monthly.enabled;
    out.push(`<div><b>Monthly:</b> ${on===false?'Disabled':on===true?'Enabled':'Configured'}</div>`);
  }
  const periodic=raw.periodically || raw.periodic;
  if (periodic) {
    const on=periodic.isEnabled ?? periodic.enabled;
    const frequency=periodic.frequency ?? periodic.interval;
    const unit=periodic.periodicallyKind || periodic.period || periodic.timeUnit || 'Hours';
    out.push(`<div><b>Periodic:</b> ${on===false?'Disabled':on===true?'Enabled':'Configured'}${on===true&&frequency!==undefined?` · every ${frequency} ${escapeHtml(String(unit))}`:''}</div>`);
  }
  const continuous=raw.continuously || raw.continuous;
  if (continuous) {
    const on=continuous.isEnabled ?? continuous.enabled;
    out.push(`<div><b>Continuous:</b> ${on===true?'Enabled':on===false?'Disabled':'Configured'}</div>`);
  }
  if (raw.afterThisJob?.isEnabled) out.push(`<div><b>After another job:</b> Enabled${raw.afterThisJob.jobName?` · ${escapeHtml(raw.afterThisJob.jobName)}`:''}</div>`);
  if (raw.retry) {
    const q=raw.retry;
    out.push(`<div><b>Retry:</b> ${q.isEnabled===false?'Disabled':'Enabled'}${q.retryCount!==undefined?` · ${q.retryCount} retries`:''}${(q.awaitMinutes??q.waitingMinutes)!==undefined?` · wait ${q.awaitMinutes??q.waitingMinutes} min`:''}</div>`);
  }
  const window=raw.backupWindow;
  if (window?.isEnabled!==undefined) out.push(`<div><b>Backup window:</b> ${window.isEnabled?'Enabled':'Disabled'}</div>`);
  return out.length ? out.join('') : automatic===true ? 'Automatic scheduling is enabled, but no recognized schedule details were returned' : 'No automatic schedule details returned';
}
function escapeHtml(v) {
  return String(v).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}
function jobProtectionSummary(job) {
  const id=String(job?.id||job?.jobId||'').toLowerCase();
  const name=String(job?.name||'').toLowerCase();
  const backups=items(DATA.backups).filter(b=>
    (id && String(b.jobId||'').toLowerCase()===id) ||
    (name && String(b.jobName||b.name||'').toLowerCase()===name)
  );
  const backupIds=new Set(backups.map(b=>String(b.id||'').toLowerCase()).filter(Boolean));
  const objects=items(DATA.backupObjects).filter(o=>
    backupIds.has(String(o.backupId||'').toLowerCase()) ||
    (id && String(o.jobId||'').toLowerCase()===id)
  );
  const points=items(DATA.restorePoints).filter(p=>
    backupIds.has(String(p.backupId||'').toLowerCase()) ||
    (id && String(p.jobId||'').toLowerCase()===id)
  );
  const countFromObjects=objects.reduce((n,o)=>n+Number(o.restorePointsCount||0),0);
  const pointCount=points.length || countFromObjects || null;
  const latest=points.map(p=>p.creationTime).filter(Boolean).sort((a,b)=>new Date(b)-new Date(a))[0] ||
    objects.map(o=>o.latestRestorePointTime||o.latestPointTime).filter(Boolean).sort((a,b)=>new Date(b)-new Date(a))[0];
  return {backups:backups.length,objects:objects.length,points:pointCount,latest};
}
// ── On-demand API helper with timeout and user priority ─────────────────────
window._vsUserBusy = 0;
async function vsApi(path, opts = {}) {
  const user = opts.user !== false, timeout = opts.timeout || 60000;
  if (window.__VEEAMSCOPE_EXPORT_DATA__) throw new Error('Not available in an offline snapshot');
  if (user) window._vsUserBusy++;
  const ctl = typeof AbortController !== 'undefined' ? new AbortController() : null;
  const timer = ctl ? setTimeout(() => ctl.abort(), timeout) : null;
  try {
    const r = await fetch('/api/fetch?path=' + encodeURIComponent(path), ctl ? { signal: ctl.signal } : {});
    let j = null; try { j = await r.json(); } catch (e) { }
    if (j && (j.error || j._error)) throw new Error(j.error || j._error);
    if (!r.ok || !j) throw new Error('HTTP ' + r.status);
    return j;
  } catch (e) {
    if (e && e.name === 'AbortError') throw new Error('No answer from the VBR server within ' + Math.round(timeout / 1000) + ' seconds');
    throw e;
  } finally { if (timer) clearTimeout(timer); if (user) window._vsUserBusy--; }
}
async function vsBackgroundGate() { while (window._vsUserBusy > 0) await new Promise(res => setTimeout(res, 300)); }
function reportFileName(M, ext) {
  const safe = String(M.meta.server || '').replace(/[^a-z0-9_-]+/gi, '_').replace(/^_+|_+$/g, '') || 'VBR_Server';
  const cust = M.meta.customer ? String(M.meta.customer).replace(/[^a-z0-9_-]+/gi, '_').replace(/^_+|_+$/g, '') : '';
  return `VeeamScope_${cust ? cust + '_' : ''}${safe}_HealthCheck_${reportIsoDate()}.${ext}`;
}
// Protected vs unprotected virtual machines: VBR inventory (vmInventory, collected at connect)
// compared with backup objects (by object ID, then name) and replica restore points (by name).
function vmProtectionStatus() {
  const inv = DATA.vmInventory && !DATA.vmInventory._error ? items(DATA.vmInventory) : [];
  const available = !!(DATA.vmInventory && Array.isArray(DATA.vmInventory.data) && (DATA.vmInventory.roots || []).length);
  const lcx = v => String(v || '').trim().toLowerCase();
  const bo = items(DATA.backupObjects);
  const platOf = o => /^(vmware|vi|vsphere)$/i.test(o.platformName || '') ? 'VMware' : /^(hyperv|hv)$/i.test(o.platformName || '') ? 'HyperV' : '';
  const ids = new Set(), names = new Set(), repNames = new Set();
  bo.forEach(o => { const p = platOf(o); if (!p) return; if (o.objectId) ids.add(p + '|' + lcx(o.objectId)); if (o.name) names.add(p + '|' + lcx(o.name)); });
  items(DATA.replicaPoints).forEach(r => { const p = platOf(r); if (p && r.name) repNames.add(p + '|' + lcx(r.name)); });
  // Veeam Agent backups of the guest OS (e.g. VM "sqlb_189" protected as computer "sqlb").
  const agentNames = new Set(bo.filter(o => /physical/i.test(o.platformName || '')).map(o => lcx(o.name).split('.')[0]).filter(Boolean));
  const viaAgentOf = n => { const v = lcx(n); return agentNames.has(v) || [...agentNames].some(a => v.startsWith(a + '_') || v.startsWith(a + '-') || v.startsWith(a + ' ')); };
  // Replica VMs created by VBR (default "_replica" suffix) are targets, not workloads.
  const isReplicaTarget = v => /_replica$/i.test(String(v.name || ''));
  const replicaTargets = inv.filter(isReplicaTarget).length;
  const rows = inv.filter(v => !isReplicaTarget(v)).map(v => {
    const backup = ids.has(v.platform + '|' + lcx(v.objectId)) || names.has(v.platform + '|' + lcx(v.name));
    const replica = repNames.has(v.platform + '|' + lcx(v.name));
    const agent = !backup && !replica && viaAgentOf(v.name);
    const off = /off/i.test(String(v.powerState || ''));
    return { ...v, backup, replica, agent, off, protected: backup || replica || agent };
  });
  const summary = ['VMware', 'HyperV'].map(p => {
    const r = rows.filter(x => x.platform === p);
    const unprotected = r.filter(x => !x.protected);
    return { platform: p, label: p === 'VMware' ? 'VMware vSphere VMs' : 'Microsoft Hyper-V VMs', total: r.length, backup: r.filter(x => x.backup).length,
      replicaOnly: r.filter(x => !x.backup && x.replica).length, agent: r.filter(x => x.agent).length,
      protectedCount: r.length - unprotected.length, unprotected, unprotectedOn: unprotected.filter(x => !x.off).length };
  }).filter(x => x.total > 0);
  // Physical computers discovered by agent protection groups, matched to agent backups by name or IP.
  const short = v => lcx(v).split('.')[0];
  const phyBo = bo.filter(o => /physical/i.test(o.platformName || ''));
  const phyNames = new Set(phyBo.flatMap(o => [lcx(o.name), short(o.name)]));
  const agents = DATA.agentEntities && !DATA.agentEntities._error ? items(DATA.agentEntities).filter(e => !e.type || /computer/i.test(e.type)) : [];
  const phyRows = agents.map(e => ({ name: e.name, protected: phyNames.has(lcx(e.name)) || phyNames.has(short(e.name)) || (e.ipAddresses || []).some(ip => phyNames.has(lcx(ip))) }));
  const others = [];
  if (phyRows.length) others.push({ platform: 'Physical', label: 'Physical computers (agent discovered)', total: phyRows.length, backup: phyRows.filter(x => x.protected).length, replicaOnly: null, unprotected: phyRows.filter(x => !x.protected) });
  // File shares (NAS) added to the inventory, matched to file backup job scope or backup objects.
  const shares = items(DATA.inventoryUnstructured).filter(x => /share|filer/i.test(x.type || ''));
  const fsIds = new Set(items(DATA.jobInventory).filter(j => /^FileBackup$/i.test(j.type || '')).flatMap(j => (j.objects || []).map(o => lcx(o.fileServerId)).filter(Boolean)));
  const nasBo = bo.filter(o => /^UnstructuredData$/i.test(o.platformName || '')).map(o => lcx(o.name).replace(/[\\/]+$/, ''));
  const shareRows = shares.map(sh => { const sp = lcx(sh.path || sh.name).replace(/[\\/]+$/, ''); return { name: sh.name, protected: fsIds.has(lcx(sh.id)) || nasBo.some(n => n === sp || n.startsWith(sp + '\\') || n.startsWith(sp + '/')) }; });
  if (shareRows.length) others.push({ platform: 'NAS', label: 'File shares (NAS)', total: shareRows.length, backup: shareRows.filter(x => x.protected).length, replicaOnly: null, unprotected: shareRows.filter(x => !x.protected) });
  others.forEach(x => { x.protectedCount = x.backup; x.unprotectedOn = null; x.agent = null; });
  return { available, rows, summary, others, replicaTargets, all: [...(available ? summary : []), ...others], errors: (DATA.vmInventory && DATA.vmInventory.errors) || [] };
}
function reportServerName() {
  return (DATA.serverInfo && DATA.serverInfo.name) || document.getElementById('inp-host')?.value || 'VBR-Server';
}
// Backups that belong to a job (matched by job ID, then by name).
function jobBackupIds(job) {
  const id = String(job?.id || job?.jobId || '').toLowerCase(), name = String(job?.name || '').toLowerCase();
  return new Set(items(DATA.backups).filter(b =>
    (id && String(b.jobId || '').toLowerCase() === id) || (name && String(b.jobName || b.name || '').toLowerCase() === name)
  ).map(b => String(b.id || '').toLowerCase()).filter(Boolean));
}
// Latest restore points of a job from the data already collected (no extra API calls).
function jobLatestRestorePoints(job, max = 5) {
  const ids = jobBackupIds(job), jid = String(job?.id || job?.jobId || '').toLowerCase(), seen = new Set();
  return [...items(DATA.restorePointsRecent), ...items(DATA.restorePoints)].filter(p => {
    const key = p.id || (p.backupObjectId + '|' + p.creationTime);
    if (seen.has(key)) return false;
    const hit = ids.has(String(p.backupId || '').toLowerCase()) || (jid && String(p.jobId || '').toLowerCase() === jid);
    if (hit) seen.add(key);
    return hit && p.creationTime;
  }).sort((a, b) => new Date(b.creationTime) - new Date(a.creationTime)).slice(0, max);
}
function malwareBadge(st) {
  const cls = st === 'Infected' ? 'error' : st === 'Suspicious' ? 'warn' : st === 'Clean' ? 'success' : 'info';
  return `<span class="badge badge-${cls}">${escapeHtml(st || '—')}</span>`;
}
function jobRestorePointsHtml(job) {
  const pts = jobLatestRestorePoints(job, 5);
  const body = pts.length ? `<table style="width:100%;font-size:11px"><thead><tr><th>Created</th><th>Object</th><th>Type</th><th>Platform</th><th>Malware status</th></tr></thead><tbody>${pts.map(p => `<tr style="background:transparent!important"><td style="padding:3px 8px;white-space:nowrap">${escapeHtml(fmtDate(p.creationTime))}</td><td style="padding:3px 8px">${escapeHtml(p.name || '—')}</td><td style="padding:3px 8px">${escapeHtml(p.type || '—')}</td><td style="padding:3px 8px">${escapeHtml(platformLabel(p.platformName))}</td><td style="padding:3px 8px">${malwareBadge(p.malwareStatus)}</td></tr>`).join('')}</tbody></table>`
    : '<div style="color:var(--text-dim);font-size:11px">No restore points from the last 8 days were returned for this job. Expand an object under Backup Inventory to load its full history.</div>';
  return `<div class="job-config-schedule"><div class="job-config-heading">Latest 5 restore points (newest first)</div>${body}</div>`;
}
async function loadAllJobCapacities() {
  const jobs=derivedJobs();
  const targets=jobs.map(job=>{
    const id=String(job.id||job.jobId||'');
    const safeId=id.replace(/[^a-zA-Z0-9_-]/g,'');
    const targetId='job-capacity-'+safeId;
    return {job,targetId};
  }).filter(x=>document.getElementById(x.targetId));
  // Limit concurrency to avoid overwhelming the VBR server on large installations.
  for (let i=0;i<targets.length;i+=4) {
    await Promise.all(targets.slice(i,i+4).map(({job,targetId})=>
      loadJobCapacity(job.id||job.jobId||'',job.name||'',targetId)
    ));
  }
}
async function loadJobCapacity(jobId, jobName, targetId) {
  const el=document.getElementById(targetId);
  if (!el || el.dataset.loading==='1' || el.dataset.loaded==='1') return;
  if (window.__VEEAMSCOPE_EXPORT_DATA__) { el.textContent='Not in offline snapshot'; return; }
  el.dataset.loading='1';
  el.textContent='Calculating…';
  try {
    const backups=items(DATA.backups).filter(b=>
      (jobId && String(b.jobId||'').toLowerCase()===String(jobId).toLowerCase()) ||
      (jobName && String(b.jobName||b.name||'').toLowerCase()===String(jobName).toLowerCase())
    );
    const ids=[...new Set(backups.map(b=>b.id).filter(Boolean))];
    if (!ids.length) { el.textContent='Not available'; el.title='No backup chain could be correlated with this job.'; return; }
    let total=0, found=false;
    for (let i=0;i<ids.length;i+=4) {
      const batch=await Promise.all(ids.slice(i,i+4).map(async id=>{
        const allFiles=[];
        for (let skip=0; ; skip+=200) {
          const path='/api/v1/backups/'+encodeURIComponent(id)+'/backupFiles?skip='+skip+'&limit=200';
          const j=await vsApi(path);
          const page=items(j);
          allFiles.push(...page);
          if (page.length<200) break;
        }
        return allFiles;
      }));
      batch.forEach(files=>files.forEach(f=>{
        const size=Number(f.backupSize??f.BackupSize);
        if (Number.isFinite(size) && size>=0) { total+=size; found=true; }
      }));
    }
    el.textContent=found?fmtBytes(total):'Not available';
    el.title='Sum of backup-file BackupSize values (bytes stored on disk).';
    el.dataset.loaded='1';
  } catch(e) {
    el.textContent='Unavailable';
    el.title='Capacity could not be collected: '+e.message;
  } finally { el.dataset.loading='0'; }
}
function formatGfsPolicy(gfs) {
  if (!gfs || typeof gfs !== 'object') return humanValue(gfs);
  if (gfs.isEnabled === false) return 'Disabled';
  const enabled = gfs.isEnabled === true ? 'Enabled' : 'Not specified';
  const parts=[`Overall: ${enabled}`];
  for (const [key,label,unit] of [
    ['weekly','Weekly','weeks'],['monthly','Monthly','months'],['yearly','Yearly','years']
  ]) {
    const v=gfs[key];
    if (!v) continue;
    const state=v.isEnabled===true?'Enabled':v.isEnabled===false?'Disabled':'Not specified';
    const retain=v.keepForNumberOfWeeks??v.keepForNumberOfMonths??v.keepForNumberOfYears;
    const desired=v.desiredTime;
    parts.push(`${label}: ${state}${desired?` (${desired})`:''}${retain!==undefined?` · keep ${retain} ${unit}`:''}`);
  }
  return parts.join(' | ');
}
function findRepositoryName(jobConfig) {
  const storage=jobConfig?.storage||{};
  const id=storage.backupRepositoryId||storage.repositoryId||
    storage.targetRepositoryId||jobConfig?.repositoryId||jobConfig?.targetRepositoryId;
  const repos=items(DATA.repos);
  const match=repos.find(r=>String(r.id||'').toLowerCase()===String(id||'').toLowerCase());
  return match?.name||match?.repositoryName||storage.backupRepositoryName||
    storage.targetRepositoryName||storage.repository?.name||storage.targetRepository?.name||
    jobConfig?.targetRepository?.name||jobConfig?.repository?.name||
    jobConfig?.targetRepositoryName||jobConfig?.repositoryName;
}
function renderInlineJobConfig(job) {
  const c = jobConfigRecord(job);
  const state = items(DATA.jobStates).find(x =>
    String(x.id||'').toLowerCase() === String(job?.id||job?.jobId||'').toLowerCase() ||
    String(x.name||'').toLowerCase() === String(job?.name||'').toLowerCase()
  ) || {};
  const storage = c.storage || c.storageOptions || {};
  const advanced = storage.advancedSettings || c.advancedSettings || {};
  const storageData = advanced.storageData || storage.storageData || {};
  const schedule = c.schedule || c.scheduleOptions || c.scheduleSettings || {};
  const vm = c.virtualMachines || c.objects || {};
  const repo = state.repositoryName || state.targetRepositoryName || findRepositoryName(c);
  const retention = storage.retentionPolicy || storage.simpleRetentionPolicy ||
    storage.retention || c.retentionPolicy || c.restorePointsToKeep;
  const gfs = storage.gfsPolicy || storage.gfsRetentionPolicy || storage.gfs ||
    c.gfsPolicy || c.gfs;
  const encryption = storageData.encryption?.isEnabled ??
    configPick(c,['storage.encryption.isEnabled','storage.isEncryptionEnabled',
      'storage.encryptionEnabled','storageOptions.isEncryptionEnabled',
      'isEncrypted','encryptionEnabled','encryption.isEnabled']);
  const compression = storageData.compressionLevel ??
    configPick(c,['storage.compressionLevel','storage.compression',
      'storageOptions.compressionLevel','compressionLevel']);
  const optimization = storageData.storageOptimization ??
    configPick(c,['storage.storageOptimization','storage.storageOptimizationType',
      'storageOptions.storageOptimization','storage.blockSize','storageOptions.blockSize']);
  const sourceCount = state.objectsCount ?? state.objectCount ??
    (Array.isArray(vm.includes) ? vm.includes.length : undefined) ??
    (Array.isArray(vm) ? vm.length : undefined);
  const enabled = c.isDisabled !== undefined ? !c.isDisabled :
    (c.isEnabled !== undefined ? c.isEnabled :
    (state.isDisabled !== undefined ? !state.isDisabled : undefined));
  const guest = guestProcessingInfo(c);
  const jobType = String(job?.type || job?.jobType || c?.type || c?.jobType || '').toLowerCase();
  const isWindowsAgentBackup = jobType === 'windowsagentbackup' ||
    jobType.includes('windowsagent') || jobType.includes('agentbackup');
  const isFileBackup = jobType === 'filebackup' || jobType.includes('filebackup');
  const isBackupCopy = jobType === 'backupcopy' || jobType === 'filebackupcopy' ||
    jobType.includes('backupcopy');
  const hideProxyConfiguration = isWindowsAgentBackup || isFileBackup || isBackupCopy;
  const backupCopyMode = configPick(c,[
    'copyMode','backupCopyMode','mode','immediateCopyMode.mode',
    'immediateCopyMode.isEnabled','schedule.immediateCopyMode.isEnabled',
    'schedule.immediateCopyMode','backupCopyOptions.copyMode'
  ]);
  const sourceJobsRaw = configPick(c,[
    'linkedJobIncludes','immediateBackupCopyJobInfo.linkedJobIncludes',
    'backupCopyJobInfo.linkedJobIncludes','sourceJobs','sourceJobIncludes',
    'backupCopyOptions.sourceJobs','linkedJobs'
  ]);
  const sourceJobs = Array.isArray(sourceJobsRaw) ? sourceJobsRaw.map(x =>
    x.name || x.jobName || x.linkedJobName || x.linkedJobUid || x.jobId || x
  ).join(', ') : sourceJobsRaw;
  const copyRetention = configPick(c,[
    'retentionPolicy','targetRetentionPolicy','backupCopyOptions.retentionPolicy',
    'immediateBackupCopyJobInfo.retentionPolicy','backupCopyJobInfo.retentionPolicy'
  ]);
  const fmtRet = r => { if (!r || typeof r !== 'object') return r; const q = r.quantity ?? r.count; if (q === undefined) return r; return `${q} ${/point/i.test(r.type || '') ? 'restore points' : /day/i.test(r.type || '') ? 'days' : String(r.type || '').toLowerCase()}`; };
  // VBR's automatic "Created by DOMAIN\user at …" text contains a user name, so it is not shown.
  const descRaw = c.description ?? state.description;
  const descClean = typeof descRaw === 'string' && /^\s*Created by .+ at .+$/i.test(descRaw) ? undefined : descRaw;
  const rows = [
    ['Description', descClean],
    ['Enabled', enabled],
    ['Repository', repo],
    ['Retention policy', fmtRet(isBackupCopy ? (copyRetention ?? retention) : retention)],
    ...(!isBackupCopy ? [
      ['GFS retention', gfs ? formatGfsPolicy(gfs) : undefined],
      ['Encryption', encryption],
      ['Compression', compression],
      ['Storage optimization', optimization],
      ['Protected objects', sourceCount],
      ['Application-aware processing', guest.app],
      ['Guest file system indexing', guest.index]
    ] : [
      ['Backup copy mode', backupCopyMode],
      ['Source jobs', sourceJobs]
    ]),
    ...(!hideProxyConfiguration ? [
      ['Backup proxy', jobBackupProxyInfo(c)],
      ['Guest interaction proxy', guest.proxy]
    ] : [])
  ];
  return `<div class="job-config-panel">
    <div class="job-config-heading">Job configuration</div>
    <div class="job-config-grid">${rows.map(([k,v])=>`<div class="job-config-item"><span>${escapeHtml(k)}</span><strong>${escapeHtml(humanValue(v))}</strong></div>`).join('')}</div>
    ${!isBackupCopy ? guestApplicationSettingsHtml(c) : ''}
    ${jobAdvancedSettingsHtml(c)}
    ${!isBackupCopy ? jobObjectScopeHtml(c) : ''}
    <div class="job-config-schedule"><div class="job-config-heading">Schedule</div>${scheduleSummary(schedule)}</div>
    ${(()=>{const q=jobProtectionSummary(job);return `<div class="job-config-schedule"><div class="job-config-heading">Backup and restore-point summary</div><div class="job-config-grid">${q.backups?`<div class="job-config-item"><span>Backup chains</span><strong>${q.backups}</strong></div>`:''}<div class="job-config-item"><span>Restore points</span><strong>${q.points===null?'Not available':q.points}</strong></div><div class="job-config-item"><span>Latest restore point</span><strong>${q.latest?escapeHtml(fmtDate(q.latest)):'Not available'}</strong></div></div></div>`})()}
    ${jobRestorePointsHtml(job)}
    
  </div>`;
}
function filterJobsTable() {
  const name   = (document.getElementById('jf-name').value||'').toLowerCase();
  const type   = document.getElementById('jf-type').value;
  const result = document.getElementById('jf-result').value;
  document.querySelectorAll('#jobs-table tbody tr').forEach(row => {
    if (row.classList.contains('job-exp-row')) { row.style.display = 'none'; return; }
    const show = (!name||row.dataset.name?.includes(name))&&(!type||row.dataset.type===type)&&(!result||row.dataset.result===result);
    row.style.display = show ? '' : 'none';
    if (!show) { const btn = row.querySelector('.exp-btn'); if (btn) btn.textContent = '▶'; }
  });
}

function toggleJobConfigSection(btn) {
  const body = btn.nextElementSibling;
  if (!body || !body.classList.contains('job-config-collapse-body')) return;
  const open = btn.getAttribute('aria-expanded') === 'true';
  btn.setAttribute('aria-expanded', open ? 'false' : 'true');
  body.hidden = open;
}

function toggleJobRow(btn) {
  const row  = btn.closest('tr');
  const next = row.nextElementSibling;
  if (!next || !next.classList.contains('job-exp-row')) return;
  const open = next.style.display !== 'none';
  next.style.display = open ? 'none' : 'table-row';
  btn.textContent    = open ? '▶' : '▼';
  if (!open) {
    const capacity = next.querySelector('[id^="job-capacity-"]');
    if (capacity) loadJobCapacity(capacity.dataset.jobId, capacity.dataset.jobName, capacity.id);
  }
}

function toggleObjRow(btn, rpId, objectId) {
  const row  = btn.closest('tr');
  const next = row.nextElementSibling;
  if (!next || !next.classList.contains('job-exp-row')) return;
  const open = next.style.display !== 'none';
  if (open) { next.style.display = 'none'; btn.textContent = '▶'; return; }
  next.style.display = 'table-row';
  btn.textContent    = '▼';
  if (objectId) loadRestorePoints(objectId, rpId);
  else { const el = document.getElementById(rpId); if (el) el.innerHTML = '<span style="color:var(--text-dim);font-size:11px">The API did not return an ID for this object, so its restore points cannot be listed.</span>'; }
}

async function loadRestorePoints(objectId, containerId) {
  const el = document.getElementById(containerId);
  if (!el || el.dataset.loaded === '1' || el.dataset.loading === '1') return;
  el.dataset.loading = '1';
  el.innerHTML = '<span style="color:var(--text-dim);font-size:11px">⟳ Loading restore points…</span>';
  const render = (pts, note) => {
    el.innerHTML = (pts.length ? `<table style="width:100%;font-size:11px">
      <thead><tr><th>Created</th><th>Type</th><th>Platform</th><th>GFS</th><th>Malware status</th></tr></thead>
      <tbody>${pts.map(p=>`<tr style="background:transparent!important">
        <td style="padding:3px 8px;white-space:nowrap">${escapeHtml(fmtDate(p.creationTime))}</td>
        <td style="padding:3px 8px">${escapeHtml(p.type||'—')}</td>
        <td style="padding:3px 8px">${escapeHtml(platformLabel(p.platformName))}</td>
        <td style="padding:3px 8px">${escapeHtml(Array.isArray(p.gfsPeriods)?(p.gfsPeriods.join(', ')||'—'):(p.gfsPeriods||'—'))}</td>
        <td style="padding:3px 8px">${malwareBadge(p.malwareStatus)}</td>
      </tr>`).join('')}</tbody></table>` : '<span style="color:var(--text-dim);font-size:11px">No restore points found</span>') +
      (note ? `<div style="color:var(--text-dim);font-size:10px;margin-top:4px">${escapeHtml(note)}</div>` : '');
  };
  // Restore points list responses may not carry backupObjectId, so match by backup ID + object name too.
  const obj = items(DATA.backupObjects).find(o => String(o.id||'').toLowerCase() === String(objectId).toLowerCase()) || {};
  const lc2 = v => String(v||'').toLowerCase();
  let byNameOnly = false;
  const localPts = () => {
    const all = [...items(DATA.restorePointsRecent), ...items(DATA.restorePoints)].filter(p => p.creationTime);
    let list = all.filter(p => lc2(p.backupObjectId) === lc2(objectId) ||
      (!p.backupObjectId && obj.backupId && lc2(p.backupId) === lc2(obj.backupId) && lc2(rpBaseName(p.name)) === lc2(obj.name)));
    if (!list.length && obj.name) { list = all.filter(p => !p.backupObjectId && lc2(rpBaseName(p.name)) === lc2(obj.name)); byNameOnly = list.length > 0; }
    return list
    .filter((p, i, a) => a.findIndex(x => (x.id||x.creationTime) === (p.id||p.creationTime)) === i)
    .sort((a, b) => new Date(b.creationTime) - new Date(a.creationTime)).slice(0, 5);
  };
  try {
    const base = '/api/v1/backupObjects/' + encodeURIComponent(objectId) + '/restorePoints?skip=0&limit=5&orderAsc=false';
    let j;
    try { j = await vsApi(base + '&orderColumn=CreationTime', { timeout: 45000 }); }
    catch (e1) { if (/No answer/.test(e1.message)) throw e1; j = await vsApi(base, { timeout: 45000 }); }
    const pts = items(j).slice().sort((a, b) => new Date(b.creationTime) - new Date(a.creationTime)).slice(0, 5);
    const total = j.pagination && Number(j.pagination.total);
    render(pts, total > pts.length ? `Showing the latest ${pts.length} of ${total} restore points.` : '');
    el.dataset.loaded = '1';
  } catch (e) {
    const pts = localPts();
    const offline = !!window.__VEEAMSCOPE_EXPORT_DATA__;
    if (pts.length) render(pts, offline ? 'Offline snapshot: restore points collected at connect time (last 8 days), latest 5' + (byNameOnly ? ', matched by object name (may include the same name from other jobs).' : '.') : 'Live query failed (' + e.message + '). Showing restore points collected at connect time (last 8 days).');
    else if (offline) el.innerHTML = '<span style="color:var(--text-dim);font-size:11px">No restore points from the last 8 days are stored in this offline snapshot.</span>';
    else el.innerHTML = `<span style="color:var(--red);font-size:11px">Could not load restore points: ${escapeHtml(e.message)}</span> <button class="btn" style="font-size:10px;padding:2px 8px;margin-left:6px" onclick="this.parentElement.dataset.loaded='';loadRestorePoints('${escapeHtml(String(objectId).replace(/[^a-zA-Z0-9_-]/g,''))}','${escapeHtml(containerId)}')">Retry</button>`;
  } finally { el.dataset.loading = '0'; }
}

// Build per-session aggregate from pre-fetched task sessions (/api/v1/taskSessions)
function metricValue(obj, names) {
  if (!obj || typeof obj !== 'object') return null;
  for (const name of names) {
    const v = obj[name];
    if (v !== undefined && v !== null && v !== '' && Number(v) > 0) return v;
  }
  return null;
}
function taskMetricSources(t) {
  return [t, t.progress, t.sessionProgress, t.statistics, t.result, t.progress?.statistics].filter(x=>x && typeof x==='object');
}
function buildTaskSessionMap(taskList=items(DATA.taskSessions)) {
  const map = {};
  taskList.forEach(t => {
    const sid = t.jobSessionId||t.parentSessionId||t.sessionId||t.session?.id||t.parentSession?.id||null;
    if (!sid) return;
    if (!map[sid]) map[sid] = { xfer:0, proc:0, read:0, bns:{}, rate:null, n:0 };
    const sources = taskMetricSources(t);
    const pick = names => { for (const src of sources) { const v=metricValue(src,names); if(v!==null)return v; } return null; };
    const xfer = pick(['transferredSize','dataTransferred','transferredBytes']);
    const proc  = pick(['processedSize','dataProcessed','processedBytes']);
    const read  = pick(['readSize','dataRead','readBytes']);
    if (xfer!==null) map[sid].xfer += Number(xfer);
    if (proc!==null) map[sid].proc += Number(proc);
    if (read!==null) map[sid].read += Number(read);
    if (!map[sid].rate) map[sid].rate = pick(['processingRate','speed','throughput']);
    let rawBn = null;
    for (const src of sources) { rawBn = src.bottleneck||src.primaryBottleneck; if(rawBn)break; }
    const bn = typeof rawBn==='string' ? rawBn : null;
    if (bn && !/^(None|NotDefined)$/i.test(bn)) map[sid].bns[bn] = (map[sid].bns[bn]||0)+1;
    map[sid].n++;
  });
  Object.values(map).forEach(m => {
    const entries = Object.entries(m.bns);
    if (entries.length) m.topBn = entries.sort((a,b)=>b[1]-a[1])[0][0];
  });
  return map;
}

function renderSessionRows(list) {
  if (!list.length) return '<tr><td colspan="9" style="text-align:center;color:var(--text-dim)">None found</td></tr>';
  // Primary: sessionId → sessionProgress from /api/v1/jobs/states (by session ID)
  const spById = {};
  items(DATA.jobStates).forEach(js => {
    if (js.sessionId && js.sessionProgress) spById[js.sessionId] = js.sessionProgress;
  });
  // Also map by job name — covers cases where session IDs don't align
  const spByName = {};
  items(DATA.jobStates).forEach(js => {
    if (js.name && js.sessionProgress) spByName[js.name] = js.sessionProgress;
  });
  return list.map(s=>{
    const start  = new Date(s.creationTime||s.startTime);
    const end    = s.endTime ? new Date(s.endTime) : null;
    const durMs  = end && !isNaN(start) ? end-start : null;
    const durStr = durMs!==null ? Math.round(durMs/60000)+'m' : '—';
    const res    = s.result||s.state;
    const sName  = s.name||s.jobName||'';
    // ID match first (most accurate), then name match (for current sessions when IDs differ)
    const sp     = spById[s.id] || (s.progress && typeof s.progress==='object' ? s.progress : null) || spByName[sName] || null;
    // Lazy-loaded per-session metrics from session logs
    const lm     = window._sessionMetrics?.[s.id] || null;
    const tm     = window._taskSessionMap?.[s.id] || null;
    // Bottleneck: session progress → task-session aggregate → parsed session logs
    const spBn   = sp?.bottleneck && sp.bottleneck!=='NotDefined' && sp.bottleneck!=='None' ? sp.bottleneck : null;
    const bn     = spBn ?? tm?.topBn ?? lm?.bn ?? null;
    const loadText = lm?.loads ? ['Source','Proxy','Network','Target'].filter(k=>lm.loads[k]!==undefined).map(k=>k+' '+lm.loads[k]+'%').join(' / ') : '—';
    // Speed: sessionProgress → log-parsed
    const spRate = sp?.processingRate && sp.processingRate!=='N/A' ? sp.processingRate : null;
    const speed  = spRate ?? lm?.speed ?? null;
    // Transferred: sessionProgress → log-parsed
    const spXfer = sp?.transferredSize > 0 ? fmtBytes(sp.transferredSize) :
                   sp?.processedSize   > 0 ? fmtBytes(sp.processedSize)   :
                   sp?.readSize        > 0 ? fmtBytes(sp.readSize)        : null;
    const xfer   = spXfer ?? lm?.xfer ?? null;
    return `<tr>
      <td>${s.name||s.jobName||'—'}</td>
      <td style="font-size:11px">${escapeHtml(jobTypeLabel(s.sessionType||s.jobType||s.type))}</td>
      <td style="font-size:11px">${escapeHtml(platformLabel(s.platformName))}</td>
      <td style="font-size:11px">${fmtDate(s.creationTime||s.startTime)}</td>
      <td style="font-size:11px">${fmtDate(s.endTime)}</td>
      <td>${durStr}</td>
      <td id="xfr-${s.id}" style="font-size:11px">${xfer??'—'}</td>
      <td id="spd-${s.id}" style="font-size:11px">${speed??'—'}</td>
      <td><span class="${resultCls(res)}" title="${resultMsg(res)}">${strVal(res)||'—'}</span></td>
    </tr>`;
  }).join('');
}

// Parse performance metrics from session log titles.
// Log entries contain text like:
//   "Primary bottleneck: Source"
//   "Load: Source 86% > Proxy 54% > Network 56% > Target 42%"
//   "Processed 214.7 GB. Transferred: 49.9 MB. Duration: 00:02:33. Processing rate: 76.2 MB/s."
function parseSessionLogs(logs) {
  let bn=null, speed=null, xfer=null, proc=null, loads={};
  const componentNames = { source:'Source', proxy:'Proxy', network:'Network', target:'Target' };
  for (const log of logs) {
    // VBR log records may expose the useful text in title, description or message.
    const t = [log.title, log.message, log.description, log.shortDescription]
      .filter(v=>typeof v==='string').join(' | ');
    if (!bn) {
      const m = t.match(/primary\s+bottleneck\s*[:=]\s*([A-Za-z]+)/i) ||
                t.match(/bottleneck\s*[:=]\s*([A-Za-z]+)/i);
      if (m && !/^(None|NotDefined)$/i.test(m[1])) bn = m[1];
    }
    // Example: Load: Source 86% > Proxy 54% > Network 56% > Target 42%
    const loadMatch = t.match(/load\s*:\s*(.+)/i);
    if (loadMatch) {
      const re = /(Source|Proxy|Network|Target)\s*[:=]?\s*(\d+(?:\.\d+)?)\s*%/ig;
      let m;
      while ((m=re.exec(loadMatch[1]))!==null) loads[componentNames[m[1].toLowerCase()]] = Number(m[2]);
    }
    if (!speed) {
      const m = t.match(/(?:processing\s+)?rate\s*[:=]\s*([\d.]+\s*(?:MB|GB|KB)\/s)/i) ||
                t.match(/([\d.]+\s*(?:MB|GB|KB)\/s)/i);
      if (m) speed = m[1];
    }
    if (!xfer) {
      const m = t.match(/transferred(?:\s+size)?\s*[:=]\s*([\d.]+\s*(?:[KMGTP]?B))/i);
      if (m) xfer = m[1];
    }
    if (!proc) {
      const m = t.match(/processed(?:\s+size)?\s*[:=]\s*([\d.]+\s*(?:[KMGTP]?B))/i);
      if (m) proc = m[1];
    }
  }
  return { bn, speed, xfer, proc, loads:Object.keys(loads).length ? loads : null };
}

// Sessions whose speed/bottleneck/transfer figures are worth fetching: the latest session of
// every job plus the most recent data-protection sessions (60 in total at most).
function metricSessionsToLoad() {
  const prot = /^(BackupJob|BackupCopyJob|ReplicaJob|AgentBackup|AgentPolicy|EndpointBackup|CopyBackup|PlatformBackupJob|PlatformSnapshotJob|PlatformSnapshotCopyJob|UnstructuredDataBackupCopy|ArchiveBackup|SqlLogBackup|OracleLogBackup|PostgreSqlLogBackup)$/i;
  const list = items(DATA.sessions).filter(s => s && s.id && prot.test(String(s.sessionType||'')))
    .sort((a, b) => new Date(b.creationTime||0) - new Date(a.creationTime||0));
  const first = [], seen = new Set(), rest = [];
  list.forEach(s => { const k = String(s.jobId || s.name || '').toLowerCase(); if (!seen.has(k)) { seen.add(k); first.push(s); } else rest.push(s); });
  return [...first, ...rest].slice(0, 60);
}
async function loadAllSessionMetrics(sessions) {
  if (!window._sessionMetrics) window._sessionMetrics = {};
  // Only fetch logs for sessions without cached metrics
  const pending = sessions.filter(s => s.id && !(s.id in window._sessionMetrics));
  if (!pending.length) return;
  const BATCH = 1;
  for (let i = 0; i < pending.length; i += BATCH) {
    await vsBackgroundGate();
    await Promise.all(pending.slice(i, i+BATCH).map(async s => {
      try {
        // Fetch task-session statistics for this parent session, then its logs (one request at a time).
        const taskPath = '/api/v1/sessions/'+encodeURIComponent(s.id)+'/taskSessions?limit=200';
        const logPath  = '/api/v1/sessions/'+encodeURIComponent(s.id)+'/logs?limit=200&orderAsc=false';
        const safe = p => vsApi(p, { user:false, timeout:30000 }).then(j => ({ ok:true, j }), () => ({ ok:false }));
        const tr = await safe(taskPath);
        await vsBackgroundGate();
        const lr = await safe(logPath);
        let m = {};
        if (tr.ok) {
          const tj = tr.j;
          if (!tj.error) {
            const perSession = buildTaskSessionMap(tj.data||tj.items||[])[s.id];
            if (perSession) m = { proc:perSession.proc>0?fmtBytes(perSession.proc):null,
              xfer:perSession.xfer>0?fmtBytes(perSession.xfer):null,
              speed:perSession.rate?String(perSession.rate):null, bn:perSession.topBn||null,
              _procBytes:perSession.proc, _xferBytes:perSession.xfer };
          }
        }
        if (lr.ok) {
          const lj = lr.j;
          if (!lj.error) {
            const parsed = parseSessionLogs(lj.records||lj.data||lj.items||[]);
            m = Object.assign({}, parsed, m);
          }
        }
        window._sessionMetrics[s.id] = m;
        // Update cells: only overwrite if we found better data than already shown
        const spdEl = document.getElementById('spd-'+s.id);
        const bnEl  = document.getElementById('bn-'+s.id);
        const loadEl = document.getElementById('load-'+s.id);
        const xfrEl = document.getElementById('xfr-'+s.id);
        if (spdEl && m.speed && spdEl.textContent==='—') spdEl.textContent = m.speed;
        if (bnEl  && m.bn)   { if (bnEl.textContent==='—') { bnEl.textContent=m.bn; bnEl.style.color='var(--blue)'; } }
        if (loadEl && m.loads) loadEl.textContent = ['Source','Proxy','Network','Target'].filter(k=>m.loads[k]!==undefined).map(k=>k+' '+m.loads[k]+'%').join(' / ');
        if (xfrEl && m.xfer && xfrEl.textContent==='—') xfrEl.textContent = m.xfer;
      } catch(e) { window._sessionMetrics[s.id] = {}; }
    }));
    if (i+BATCH < pending.length) await new Promise(res=>setTimeout(res,50));
  }
  // Refresh Jobs table metric cells after all metrics loaded
  document.querySelectorAll('#jobs-table tr.job-main-row[data-lastsess]').forEach(row => {
    const sid = row.dataset.lastsess;
    if (!sid) return;
    const m = window._sessionMetrics[sid];
    if (!m) return;
    const procCell = row.querySelector('.jm-proc');
    const xfrCell = row.querySelector('.jm-xfr');
    const spdCell = row.querySelector('.jm-spd');
    const bnCell  = row.querySelector('.jm-bn');
    if (procCell && m.proc && procCell.textContent==='—') procCell.textContent = m.proc;
    if (xfrCell && m.xfer  && xfrCell.textContent==='—') xfrCell.textContent = m.xfer;
    if (spdCell && m.speed && spdCell.textContent==='—') spdCell.textContent = m.speed;
    if (bnCell  && m.bn    && bnCell.textContent==='—')  { bnCell.textContent=m.bn; bnCell.style.color='var(--orange)'; }
  });
}

function isDataSession(s) {
  const t = String(s.sessionType || s.jobType || s.type || '');
  return /backup|copy|replica|restore|agent|policy|surebackup|cdp|archive|tape/i.test(t) && !/resynchron|discovery|rescan/i.test(t);
}
window._sessPage = 50;
function sessMore() { window._sessPage += 50; filterSessionsText(true); }
function filterSessions(result) {
  window._sessResultFilter = result;
  filterSessionsText();
}

function clearSessFilters() {
  window._sessResultFilter = '';
  document.getElementById('sess-search').value = '';
  document.getElementById('sess-type-filter').value = '';
  filterSessionsText();
}

function filterSessionsText(keepPage) {
  if (!keepPage) window._sessPage = 50;
  const txt = (document.getElementById('sess-search')?.value||'').toLowerCase();
  const typ = document.getElementById('sess-type-filter')?.value||'';
  const res = window._sessResultFilter||'';
  const sys = document.getElementById('sess-show-system')?.checked === true;
  const all = window._allSessions||[];
  const filtered = all.filter(s => {
    const name = (s.name||'').toLowerCase();
    const r    = strVal(s.result||s.state);
    const t    = s.sessionType||s.jobType||s.type||'';
    return (sys||isDataSession(s)) && (!txt||name.includes(txt)) && (!typ||t===typ) && (!res||r===res);
  });
  const shown = filtered.slice(0, window._sessPage);
  const tbody = document.getElementById('sess-tbody');
  if (tbody) tbody.innerHTML = renderSessionRows(shown);
  const more = document.getElementById('sess-more');
  if (more) { more.style.display = filtered.length > shown.length ? '' : 'none'; more.textContent = `Show 50 more (${shown.length} of ${filtered.length} shown)`; }
  const lbl = document.getElementById('sess-filter-label');
  if (lbl) lbl.textContent = `(${filtered.length} of ${all.length}${sys ? '' : ' · system tasks hidden'})`;
}

function renderSessions() {
  const list = items(DATA.sessions);
  const byResult = {};
  list.filter(isDataSession).forEach(s=>{const r=strVal(s.result||s.state)||'unknown'; byResult[r]=(byResult[r]||0)+1;});
  window._allSessions      = list;
  window._taskSessionMap   = buildTaskSessionMap();
  window._sessionMetrics   = {};
  window._sessMetricLogged = false;
  window._sessDbgLogged    = false;
  window._sessResultFilter = '';
  const types = [...new Set(list.map(s=>s.sessionType||s.jobType||s.type).filter(Boolean))].sort();
  const total = DATA.sessions?.pagination?.total || list.length;
  document.getElementById('badge-sessions').textContent = list.filter(isDataSession).length;
  const tsRaw     = DATA.taskSessions;
  const tsItems   = items(tsRaw);
  const tsErr     = tsRaw?._error||null;
  const tsMatched = Object.keys(window._taskSessionMap).length;
  // Count spMap matches for debug
  const spMapLocal = {};
  items(DATA.jobStates).forEach(js => { if (js.sessionId && js.sessionProgress) spMapLocal[js.sessionId] = 1; });
  const spMatched = list.filter(s => spMapLocal[s.id]).length;
  const sampleSessionId = list[0]?.id||'none';
  const sampleSpId = Object.keys(spMapLocal)[0]||'none';
  document.getElementById('sessions-body').innerHTML = `
    ${errNote('sessions')}
    <div class="card-grid">
      <div class="card"><div class="card-label">Backup Sessions Loaded</div><div class="card-value">${list.filter(isDataSession).length}</div>
        <div class="card-detail">${DATA.sessions && DATA.sessions.backupOnly ? `newest backup sessions from the last 30 days (up to 500)` : `from the latest ${list.length} sessions${total > list.length ? ` (of ${total} on the server)` : ''}`}; 30-day totals are on the Overview</div>
      </div>
      ${Object.entries(byResult).map(([r,c])=>`<div class="card" style="cursor:pointer" onclick="filterSessions('${r}')" title="Click to filter">
        <div class="card-label">${r==='None'?'Running / no result':r}</div>
        <div class="card-value ${r==='Success'?'green':r==='Failed'?'red':r==='Warning'?'orange':''}">${c}</div>
      </div>`).join('')}
    </div>
    <div class="tbl-wrap">
      <div class="tbl-title">
        <span>Sessions <span id="sess-filter-label" style="font-size:11px;color:var(--text-dim);font-family:inherit;font-weight:normal"></span></span>
        <div style="display:flex;gap:6px;align-items:center;flex-wrap:wrap">
          <input id="sess-search" type="text" placeholder="Filter by name…" class="f-input" style="width:160px" onkeyup="filterSessionsText()">
          <select id="sess-type-filter" class="f-input" onchange="filterSessionsText()">
            <option value="">All Types</option>
            ${types.map(t=>`<option value="${t}">${escapeHtml(jobTypeLabel(t))}</option>`).join('')}
          </select>
          <label style="font-size:11px;color:var(--text-dim);display:flex;gap:4px;align-items:center;cursor:pointer"><input type="checkbox" id="sess-show-system" onchange="filterSessionsText()"> Show system tasks</label>
          <button class="f-btn" onclick="clearSessFilters()">Clear</button>
        </div>
      </div>
      <table>
        <thead><tr><th>Job Name</th><th>Type</th><th>Platform</th><th>Start</th><th>End</th><th>Duration</th><th>Transferred</th><th>Speed (MB/s)</th><th>Result</th></tr></thead>
        <tbody id="sess-tbody"></tbody>
      </table>
      <button class="btn-dim" id="sess-more" style="margin:10px 12px 12px;display:none" onclick="sessMore()"></button>
    </div>
  `;
  filterSessionsText();
}


function safeItems(key) {
  const v = DATA[key];
  if (!v || v._error) return [];
  return items(v);
}
function fmtAge(dateValue) {
  if (!dateValue) return '—';
  const d = new Date(dateValue);
  if (isNaN(d)) return '—';
  const days = Math.max(0, Math.floor((Date.now()-d.getTime())/86400000));
  return days + ' days';
}
function groupCount(list, selector) {
  const out = {};
  list.forEach(x => {
    const k = selector(x) || 'Unknown';
    out[k] = (out[k] || 0) + 1;
  });
  return Object.entries(out).sort((a,b)=>b[1]-a[1]);
}
function renderBackupInventory() {
  const backups = safeItems('backups');
  const repos = safeItems('repos');
  const jobs = safeItems('jobInventory');
  const objects = safeItems('backupObjects');
  const repoMap = Object.fromEntries(repos.map(r=>[r.id,r.name||r.repository?.name||r.id]));
  const jobIds = new Set(jobs.map(j=>j.id).filter(Boolean));
  const byPlatform = groupCount(backups, b=>b.platformName||b.platform||b.type);
  const byRepo = groupCount(backups, b=>repoMap[b.repositoryId]||b.repositoryName||b.repository?.name||b.repositoryId);
  const orphan = backups.filter(b=>b.jobId && jobIds.size && !jobIds.has(b.jobId));
  const jobLinked = backups.filter(b=>b.jobId && jobIds.has(b.jobId)).length;
  const body = document.getElementById('backups-body');
  body.innerHTML = `
    ${errNote('backups')}
    <div class="card-grid">
      <div class="card"><div class="card-label">Total Backups</div><div class="card-value">${backups.length}</div></div>
      <div class="card"><div class="card-label">Configured Jobs</div><div class="card-value">${jobs.length || '—'}</div></div>
      <div class="card"><div class="card-label">Protected Objects</div><div class="card-value">${uniqueObjectCount(objects)}</div>${uniqueObjectCount(objects)<objects.length?`<div class="card-detail">unique; ${objects.length} backup entries</div>`:''}</div>
      <div class="card"><div class="card-label">Backups Linked to Jobs</div><div class="card-value">${jobLinked}</div></div>
      <div class="card"><div class="card-label">Potential Orphan Backups</div><div class="card-value ${orphan.length?'orange':''}">${orphan.length}</div><div class="card-detail">${jobIds.size?'Backups whose job no longer exists in VBR':'Job list not available, so this check was skipped'}</div></div>
    </div>
    <div class="overview-grid">
      <div class="tbl-wrap"><div class="tbl-title">Backups by Platform / Workload</div><table><thead><tr><th>Platform</th><th>Count</th></tr></thead><tbody>${byPlatform.map(([k,v])=>`<tr><td>${escapeHtml(platformLabel(k))}</td><td>${v}</td></tr>`).join('')||'<tr><td colspan="2">No backup inventory returned</td></tr>'}</tbody></table></div>
      <div class="tbl-wrap"><div class="tbl-title">Backups by Repository</div><table><thead><tr><th>Repository</th><th>Count</th></tr></thead><tbody>${byRepo.map(([k,v])=>`<tr><td>${k}</td><td>${v}</td></tr>`).join('')||'<tr><td colspan="2">Repository relationship not exposed in returned records</td></tr>'}</tbody></table></div>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Backup Inventory (${backups.length})</div><table><thead><tr><th>Name</th><th>Platform</th><th>Type</th><th>Job</th><th>Repository</th><th>Created</th></tr></thead><tbody>
    ${backups.map(b=>`<tr><td>${b.name||'—'}</td><td>${escapeHtml(platformLabel(b.platformName||b.platform))}</td><td>${escapeHtml(niceName(b.type))}</td><td>${escapeHtml((()=>{if(!b.jobId)return '—';const j=[...items(DATA.jobs),...items(DATA.jobStates)].find(x=>String(x.id||'').toLowerCase()===String(b.jobId).toLowerCase());return j?j.name:'Job no longer exists';})())}</td><td>${repoMap[b.repositoryId]||b.repositoryName||b.repository?.name||'—'}</td><td>${fmtDate(b.creationTime)}</td></tr>`).join('')||'<tr><td colspan="6">No backups returned</td></tr>'}
    </tbody></table></div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw backups JSON</div><div class="raw-panel">${safeJson(DATA.backups)}</div>`;
}
function renderRestorePointHealth() {
  const points = safeItems('restorePoints');
  const objects = safeItems('backupObjects');
  const byObject = {};
  points.forEach(p=>{
    const id=p.backupObjectId||p.objectId||rpBaseName(p.name)||'unknown';
    (byObject[id] ||= []).push(p);
  });
  Object.values(byObject).forEach(a=>a.sort((x,y)=>new Date(y.creationTime||0)-new Date(x.creationTime||0)));
  const objectIds = new Set(Object.keys(byObject));
  const noPoints = objects.filter(o=>o.id && !objectIds.has(o.id) && !points.some(p=>p.name && rpBaseName(p.name)===o.name));
  const sorted = points.map(p=>p.creationTime).filter(Boolean).map(x=>new Date(x)).filter(d=>!isNaN(d)).sort((a,b)=>a-b);
  const oldest = sorted.length ? sorted[0] : null;
  const newest = sorted.length ? sorted[sorted.length-1] : null;
  const buckets = {'0–1 day':0,'2–7 days':0,'8–30 days':0,'31–90 days':0,'Over 90 days':0,'Unknown date':0};
  points.forEach(p=>{
    const d=new Date(p.creationTime);
    if(!p.creationTime||isNaN(d)){buckets['Unknown date']++;return;}
    const age=Math.floor((Date.now()-d.getTime())/86400000);
    buckets[age<=1?'0–1 day':age<=7?'2–7 days':age<=30?'8–30 days':age<=90?'31–90 days':'Over 90 days']++;
  });
  const malware = groupCount(points.filter(p=>p.malwareStatus),p=>p.malwareStatus);
  document.getElementById('restorepoints-body').innerHTML = `
    ${errNote('restorePoints')}
    <div class="card-grid">
      <div class="card"><div class="card-label">Restore Points Loaded</div><div class="card-value">${points.length}</div><div class="card-detail">${(()=>{const t=Number(DATA.restorePoints?.pagination?.total);return Number.isFinite(t)&&t>points.length?`the latest ${points.length} of ${t} in VBR`:`the latest ${points.length} loaded`;})()}</div></div>
      <div class="card"><div class="card-label">Protected Objects</div><div class="card-value">${uniqueObjectCount(objects)}</div>${uniqueObjectCount(objects)<objects.length?`<div class="card-detail">unique; ${objects.length} backup entries</div>`:''}</div>
      <div class="card"><div class="card-label">Objects Without Points</div><div class="card-value ${noPoints.length?'orange':''}">${noPoints.length}</div><div class="card-detail">no restore point found among the points loaded</div></div>
      <div class="card"><div class="card-label">Oldest Point Loaded</div><div class="card-value" style="font-size:18px">${oldest?fmtDate(oldest.toISOString()):'—'}</div></div>
      <div class="card"><div class="card-label">Latest Restore Point</div><div class="card-value" style="font-size:18px">${newest?fmtDate(newest.toISOString()):'—'}</div></div>
    </div>
    <div class="overview-grid">
      <div class="tbl-wrap"><div class="tbl-title">Restore Point Age Distribution</div><table><thead><tr><th>Age</th><th>Count</th></tr></thead><tbody>${Object.entries(buckets).map(([k,v])=>`<tr><td>${k}</td><td>${v}</td></tr>`).join('')}</tbody></table></div>
      <div class="tbl-wrap"><div class="tbl-title">Malware Status (where returned)</div><table><thead><tr><th>Status</th><th>Count</th></tr></thead><tbody>${malware.map(([k,v])=>`<tr><td>${k}</td><td>${v}</td></tr>`).join('')||'<tr><td colspan="2">No malware status in restore-point response</td></tr>'}</tbody></table></div>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Latest Restore Point per Object</div><table><thead><tr><th>Object</th><th>Platform</th><th>Latest Point</th><th>Age</th><th>Malware</th><th>State</th></tr></thead><tbody>
    ${Object.entries(byObject).map(([id,a])=>{const p=a[0];return `<tr><td>${p.name||id}</td><td>${escapeHtml(platformLabel(p.platformName))}</td><td>${fmtDate(p.creationTime)}</td><td>${fmtAge(p.creationTime)}</td><td>${p.malwareStatus||'—'}</td><td>${p.state||p.status||'—'}</td></tr>`}).join('')||'<tr><td colspan="6">No restore points returned</td></tr>'}
    </tbody></table></div>
    ${noPoints.length?`<div class="tbl-wrap"><div class="tbl-title">Objects with No Matched Restore Points</div><table><thead><tr><th>Name</th><th>Platform</th></tr></thead><tbody>${noPoints.map(o=>`<tr><td>${o.name||'—'}</td><td>${escapeHtml(platformLabel(o.platformName))}</td></tr>`).join('')}</tbody></table></div>`:''}
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw restore points JSON</div><div class="raw-panel">${safeJson(DATA.restorePoints)}</div>`;
}
function toggleReplicaRow(btn) {
  const row=btn.closest('tr'), detail=row?.nextElementSibling;
  if(!detail || !detail.classList.contains('replica-exp-row')) return;
  const open=detail.style.display!=='none';
  detail.style.display=open?'none':'table-row';
  btn.textContent=open?'▶':'▼';
}
function renderReplication() {
  const reps=safeItems('replicas'), points=safeItems('replicaPoints');
  const byReplica={};
  points.forEach(p=>{(byReplica[p.replicaId] ||= []).push(p);});
  Object.values(byReplica).forEach(a=>a.sort((x,y)=>new Date(y.creationTime||0)-new Date(x.creationTime||0)));
  const stale=reps.filter(r=>{const p=(byReplica[r.id]||[])[0];return !p || !p.creationTime || (Date.now()-new Date(p.creationTime).getTime())>86400000;});
  const allJobs=[...items(DATA.jobs),...items(DATA.jobDetails),...items(DATA.jobStates)];
  const uniqueJobs=[...new Map(allJobs.map(j=>[String(j.id||j.jobId||j.name||Math.random()),j])).values()];
  const platformOf=j=>String(j.platform||j.platformName||j.sourcePlatform||j.targetPlatform||'').toLowerCase();
  const typeOf=j=>String(j.type||j.jobType||j.sessionType||'').toLowerCase();
  const hypervReplicas=uniqueJobs.filter(j=>(typeOf(j).includes('replica')||typeOf(j)==='replica')&&(platformOf(j).includes('hyperv')||platformOf(j).includes('hyper-v')));
  const proxmoxReplicas=uniqueJobs.filter(j=>(typeOf(j).includes('replica')||typeOf(j)==='replica')&&(platformOf(j).includes('proxmox')||platformOf(j)==='pve'));
  const cdpData=items(DATA.cdpPolicies).length+items(DATA.cdpReplicas).length+items(DATA.cdpReplicaSessions).length;
  document.getElementById('replication-body').innerHTML=`
    ${errNote('replicas')}
    <div class="card-grid">
      <div class="card"><div class="card-label">Total Replicas</div><div class="card-value">${reps.length}</div></div>
      <div class="card"><div class="card-label">Replica Points</div><div class="card-value">${points.length}</div></div>
      <div class="card"><div class="card-label">Stale / Missing Latest Point</div><div class="card-value ${stale.length?'orange':''}">${stale.length}</div><div class="card-detail">Stale threshold currently 24 hours</div></div>
    </div>
    <div class="tbl-wrap" style="margin:10px 0">
      <div class="tbl-title">Replication Technology Coverage</div>
      <div class="job-config-grid">
        <div class="job-config-item"><span>VMware replication</span><strong>${reps.some(r=>String(r.platformName||'').toLowerCase().includes('vmware'))?'Detected':'No VMware replicas detected'}</strong></div>
        <div class="job-config-item"><span>Hyper-V to Hyper-V replication</span><strong>${hypervReplicas.length?`${hypervReplicas.length} job(s) detected`:'No Hyper-V replication jobs detected in the available VBR job inventory'}</strong></div>
        <div class="job-config-item"><span>Proxmox to Proxmox replication</span><strong>${proxmoxReplicas.length?`${proxmoxReplicas.length} job(s) detected`:'No Proxmox replication jobs detected in the available VBR job inventory'}</strong></div>
        <div class="job-config-item"><span>Continuous Data Protection (CDP)</span><strong>${cdpData?`${cdpData} CDP record(s) returned`:'Not available from the VBR REST API'}</strong></div>
      </div>
      <div class="job-config-footnote">VBR reports VMware replica jobs here. Hyper-V replica jobs and CDP policies are not reported by the VBR REST API.</div>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Replicas and Latest Recovery Points — click ▶ for job and point details</div>
    <table><thead><tr><th style="width:24px" data-nosort></th><th>Replica</th><th>Platform</th><th>State</th><th>Job</th><th>Latest Point</th><th>Age</th><th>Point State</th><th>Malware</th></tr></thead><tbody>
    ${reps.map((r,i)=>{
      const rp=(byReplica[r.id]||[]), p=rp[0];
      const job=items(DATA.jobDetails).find(j=>String(j.id||'').toLowerCase()===String(r.jobId||'').toLowerCase()) ||
        items(DATA.jobs).find(j=>String(j.id||'').toLowerCase()===String(r.jobId||'').toLowerCase()) ||
        items(DATA.jobStates).find(j=>String(j.id||'').toLowerCase()===String(r.jobId||'').toLowerCase()) || {id:r.jobId,name:r.name};
      const cfg=jobConfigRecord(job);
      const objNames=[...new Set(rp.map(x=>x.name).filter(Boolean))];
      const schedule=cfg.schedule||cfg.scheduleOptions||{};
      const expId='replica-detail-'+i;
      return `<tr><td><button class="exp-btn" onclick="toggleReplicaRow(this)" title="Show replica job and recovery point details">▶</button></td>
        <td>${escapeHtml(r.name||'—')}</td><td>${escapeHtml(platformLabel(r.platformName))}</td><td>${escapeHtml(r.state||'—')}</td>
        <td>${escapeHtml(job.name&&job.name!==r.name?job.name:(job.name||'—'))}</td><td>${fmtDate(p?.creationTime)}</td><td>${fmtAge(p?.creationTime)}</td>
        <td>${escapeHtml(p?.state||'—')}</td><td>${escapeHtml(p?.malwareStatus||'—')}</td></tr>
      <tr class="replica-exp-row" style="display:none"><td colspan="9"><div class="job-config-panel">
        <div class="job-config-heading">Replication job details — ${escapeHtml(job.name||r.name||'')}</div>
        <div class="job-config-grid">
          <div class="job-config-item"><span>Replica points</span><strong>${rp.length}</strong></div>
          <div class="job-config-item"><span>Replicated objects</span><strong>${objNames.length||'Not reported'}</strong></div>
          <div class="job-config-item"><span>Latest recovery point</span><strong>${p?escapeHtml(fmtDate(p.creationTime)):'Not available'}</strong></div>
          <div class="job-config-item"><span>Latest point age</span><strong>${p?escapeHtml(fmtAge(p.creationTime)):'Not available'}</strong></div>
          <div class="job-config-item"><span>Job enabled</span><strong>${cfg.isDisabled!==undefined?(cfg.isDisabled?'Disabled':'Enabled'):(cfg.isEnabled!==undefined?(cfg.isEnabled?'Enabled':'Disabled'):'Not available')}</strong></div>
          <div class="job-config-item"><span>Job description</span><strong>${escapeHtml(cfg.description||'Not available')}</strong></div>
        </div>
        <div class="job-config-schedule"><div class="job-config-heading">Schedule</div>${scheduleSummary(schedule)}</div>
        <div class="job-config-schedule"><div class="job-config-heading">Recovery point history (${rp.length})</div>
          ${rp.length?`<table style="width:100%"><thead><tr><th>Object</th><th>Created</th><th>State</th><th>Malware</th></tr></thead><tbody>${rp.map(x=>`<tr><td>${escapeHtml(x.name||'—')}</td><td>${fmtDate(x.creationTime)}</td><td>${escapeHtml(x.state||'—')}</td><td>${escapeHtml(x.malwareStatus||'—')}</td></tr>`).join('')}</tbody></table>`:'No replica recovery points returned'}
        </div>
      </div></td></tr>`;
    }).join('')||'<tr><td colspan="9">No replicas returned</td></tr>'}
    </tbody></table></div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw replica JSON</div><div class="raw-panel">${safeJson({replicas:DATA.replicas,replicaPoints:DATA.replicaPoints})}</div>`;
}
function renderConfigSecurity() {
  const exclusions=safeItems('globalExclusions');
  const creds=safeItems('credentials'), cloudCreds=safeItems('cloudCredentials'), enc=safeItems('encryptionPasswords');
  const gen=DATA.generalOptions||{}, email=DATA.emailSettings||{}, notif=DATA.notifications||{}, forward=DATA.eventForwarding||{};
  const kv=(label,val)=>`<div class="kv-row"><span class="kv-key">${label}</span><span class="kv-val">${val===undefined||val===null||val===''?'—':val===true?'Yes':val===false?'No':val}</span></div>`;
  const credRows=[...creds.map(c=>({...c,_kind:'Credential'})),...cloudCreds.map(c=>({...c,_kind:'Cloud Credential'}))];
  document.getElementById('configsecurity-body').innerHTML=`
    ${errNote('globalExclusions')}${errNote('credentials')}${errNote('cloudCredentials')}${errNote('encryptionPasswords')}
    <div class="card-grid">
      <div class="card"><div class="card-label">Global Exclusions</div><div class="card-value">${exclusions.length}</div></div>
      <div class="card"><div class="card-label">Credentials</div><div class="card-value">${creds.length+cloudCreds.length}</div></div>
      <div class="card"><div class="card-label">Encryption Password Entries</div><div class="card-value">${enc.length}</div><div class="card-detail">Metadata only; no secrets displayed</div></div>
    </div>
    ${(()=>{const backs=items(DATA.backups);const flags=backs.map(b=>b.isEncrypted??b.encryptionEnabled??b.encrypted??b.storage?.isEncryptionEnabled).filter(v=>typeof v==='boolean');const jobFlags=items(DATA.jobDetails).map(j=>j.storage?.advancedSettings?.storageData?.encryption?.isEnabled).filter(v=>typeof v==='boolean');const encrypted=flags.filter(Boolean).length;const encryptedJobs=jobFlags.filter(Boolean).length;const backupLabel=flags.length?String(encrypted):jobFlags.length?`Not available per backup ( ${encryptedJobs} configured jobs encrypted )`:'Not reported by backup/job API';return `<div class="tbl-wrap" style="margin-top:10px"><div class="tbl-title">Encryption Configuration Indicators</div>${kv('Encrypted backup objects',backupLabel)}${kv('Jobs with encryption enabled',jobFlags.length?`${encryptedJobs} of ${jobFlags.length}`:'Not reported by job detail API')}${kv('Encryption password records',enc.length)}</div>`})()}
    <div class="overview-grid">
      <div class="tbl-wrap"><div class="tbl-title">Global VM Exclusions</div><table><thead><tr><th>VM / Object</th><th>Platform</th><th>Host</th><th>Note</th></tr></thead><tbody>${exclusions.map(x=>{const o=x.inventoryObject||{};return `<tr><td>${escapeHtml(o.name||x.name||'—')}</td><td>${escapeHtml(o.platform||'—')}</td><td>${escapeHtml(o.hostName||'—')}</td><td>${escapeHtml(x.note||'—')}</td></tr>`}).join('')||'<tr><td colspan="4">No exclusions returned</td></tr>'}</tbody></table></div>
      <div class="tbl-wrap"><div class="tbl-title">Credential Inventory (counts only)</div><table><thead><tr><th>Kind</th><th>Credential type</th><th style="text-align:right">Count</th></tr></thead><tbody>${(()=>{const g={};credRows.forEach(c=>{const k=c._kind+'|'+(c.type||c.credentialsType||'Standard');g[k]=(g[k]||0)+1;});const r=Object.entries(g).sort((x,y)=>y[1]-x[1]);return r.length?r.map(([k,n])=>{const [kind,t]=k.split('|');return `<tr><td>${escapeHtml(kind)}</td><td>${escapeHtml(reportHuman(t))}</td><td style="text-align:right">${n}</td></tr>`}).join('')+`<tr><td colspan="2" style="color:var(--text-dim)">Account names are never shown.</td><td style="text-align:right;font-weight:700">${credRows.length}</td></tr>`:'<tr><td colspan="3">No credential records returned</td></tr>'})()}</tbody></table></div>
    </div>
    <div class="overview-grid">
      <div class="tbl-wrap"><div class="tbl-title">VBR Users, Groups &amp; Assigned Roles (counts only)</div><table><thead><tr><th>Assigned role</th><th>Type</th><th style="text-align:right">Accounts</th><th style="text-align:right">Service accounts</th><th style="text-align:right">MFA on</th></tr></thead><tbody>${(()=>{const g={};safeItems('securityUsers').forEach(u=>{const roles=Array.isArray(u.roles)?u.roles.map(r=>r.name).filter(Boolean):[];const role=u.role||u.roleName||u.assignedRole||roles.join(', ')||'Not assigned';const k=role+'|'+(u.type||'—');const e=g[k]=g[k]||{n:0,svc:0,mfa:0,mfaKnown:0};e.n++;if(u.isServiceAccount===true)e.svc++;if(u.mfaEnabled!==undefined&&u.mfaEnabled!==null){e.mfaKnown++;if(u.mfaEnabled===true)e.mfa++;}});const r=Object.entries(g);return r.length?r.map(([k,e])=>{const [role,t]=k.split('|');return `<tr><td>${escapeHtml(role)}</td><td>${escapeHtml(t==='—'?t:niceName(t))}</td><td style="text-align:right">${e.n}</td><td style="text-align:right">${e.svc}</td><td style="text-align:right;color:${e.mfaKnown&&e.mfa<e.n?'var(--red)':'inherit'}">${e.mfaKnown?e.mfa+' of '+e.n:'—'}</td></tr>`}).join('')+'<tr><td colspan="5" style="color:var(--text-dim)">User and group names are never shown.</td></tr>':'<tr><td colspan="5">No user or group records returned</td></tr>'})()}</tbody></table></div>
      <div class="tbl-wrap"><div class="tbl-title">Global Security Settings</div><div style="padding:12px">${(()=>{const sec=DATA.securitySettings||{};const value=sec.mfaEnabled;return `<div class="kv-row"><span class="kv-key">MFA Enabled</span><span class="kv-val">${value===true?'<span style="color:var(--green)">Yes</span>':value===false?'<span style="color:var(--red)">No</span>':sec._error?'API error: '+escapeHtml(sec._error):'Not returned by API'}</span></div>`})()}</div></div>
    </div>
    <div class="overview-grid">
      <div class="tbl-wrap"><div class="tbl-title">General VBR Options</div><div style="padding:12px">${kv('Notifications enabled',gen.notificationEnabled??gen.notificationsEnabled)}${kv('Email notifications',email.notificationsEnabled)}${kv('SMTP server',email.smtpServerName||email.mailServer)}${kv('Notify on success',email.emailSettings?.notifyOnSuccess)}${kv('Notify on warning',email.emailSettings?.notifyOnWarning)}${kv('Notify on failure',email.emailSettings?.notifyOnFailure)}${kv('Storage threshold notifications',notif.storageSpaceThresholdEnabled)}${kv('Datastore threshold notifications',notif.datastoreSpaceThresholdEnabled)}</div></div>
      <div class="tbl-wrap"><div class="tbl-title">Event Forwarding</div><div style="padding:12px">${kv('Syslog configured',!!forward.syslogServer)}${kv('SNMP servers',Array.isArray(forward.SNMPServers)?forward.SNMPServers.length:'—')}${kv('Syslog event filters',Array.isArray(forward.syslogEventFiltering)?forward.syslogEventFiltering.length:'—')}</div></div>
    </div>
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw configuration JSON</div><div class="raw-panel">${safeJson({generalOptions:DATA.generalOptions,emailSettings:DATA.emailSettings,notifications:DATA.notifications,eventForwarding:DATA.eventForwarding,credentials:DATA.credentials,cloudCredentials:DATA.cloudCredentials,encryptionPasswords:DATA.encryptionPasswords})}</div>`;
}
function renderSecurity() {
  const analyzerData  = DATA.securityAnalyzer;
  const lastRunData   = DATA.securityLastRun;
  const hasErr        = analyzerData && analyzerData._error;
  const bpList        = items(analyzerData);

  // Normalize the API status values into the three dashboard categories.
  // VBR/API versions may return Failed/Warning/Passed OR Violation/OK/etc.
  const securityCategory = status => {
    const v = String(status ?? '').trim().toLowerCase().replace(/[\s_-]+/g, '');
    if (['failed','failure','warning','violation','noncompliant','notcompliant','error'].includes(v)) return 'Violation';
    if (['passed','pass','success','ok','compliant','compliance'].includes(v)) return 'OK';
    return 'Unable to Check';
  };
  const categoryOrder = { 'Violation':0, 'Unable to Check':1, 'OK':2 };
  const sorted = [...bpList].sort((a,b)=>categoryOrder[securityCategory(a.status)]-categoryOrder[securityCategory(b.status)]);

  // Counts are calculated from the same normalized records shown in the table.
  const counts = { 'Violation':0, 'OK':0, 'Unable to Check':0 };
  bpList.forEach(b=>{ counts[securityCategory(b.status)]++; });
  const violationCount = counts['Violation'];
  const okCount = counts['OK'];
  const unableCount = counts['Unable to Check'];
  const okPercent = bpList.length ? (okCount / bpList.length * 100) : 0;
  const issues = violationCount;
  const badgeEl = document.getElementById('badge-security');
  if (badgeEl) {
    badgeEl.textContent = issues > 0 ? issues : '';
    badgeEl.style.background = issues > 0 ? 'var(--red)' : '';
    badgeEl.style.color      = issues > 0 ? '#fff'       : '';
  }

  const lastRunStr = lastRunData && !lastRunData._error
    ? (lastRunData.startTime||lastRunData.endTime||lastRunData.lastRunTime||JSON.stringify(lastRunData)) : null;

  const iconFor  = s => securityCategory(s)==='OK'?'✔':securityCategory(s)==='Violation'?'✗':'…';
  const colorFor = s => securityCategory(s)==='OK'?'var(--green)':securityCategory(s)==='Violation'?'var(--red)':'var(--orange)';
  const badgeCls = s => securityCategory(s)==='OK'?'success':securityCategory(s)==='Violation'?'error':'warn';

  // ── Security Summary checkmarks ──────────────────────────────────────────
  const repos   = items(DATA.repos);
  const immutable   = repos.some(r => r.bucket?.immutability?.isEnabled || r.isImmutabilityEnabled || r.repository?.isImmutabilityEnabled);
  const trData      = DATA.trafficRules;
  const trArr       = trData && !trData._error ? (Array.isArray(trData)?trData:trData.rules||trData.trafficRules||items(trData)) : [];
  const trafficEnc  = (trData?.isEncryptionEnabled) || trArr.some(r=>r.encryptionEnabled);
  const cb          = DATA.configBackup||{};
  const cfgEnc      = cb.encryption?.isEnabled || cb.isEncrypted || false;
  const mfaData     = DATA.mfa;
  const mfaEnabled  = mfaData && !mfaData._error ? (mfaData.mfaEnabled ?? mfaData.isEnabled ?? mfaData.enabled ?? false) : false;
  const jeDash = jobEncCount();
  const backupFileEnc = items(DATA.backupObjects).some(o=>o.isEncrypted||o.encryption?.isEnabled) || jeDash.enc > 0;

  // ── Malware Detection Settings (VBR REST API 1.3-rev2 schema) ────────────
  const mlConf = DATA.malwareSettings;
  const mlOk = mlConf && !mlConf._error && Object.keys(mlConf).length > 0;
  const enc = mlConf?.encryptionDetectionSettings || {};
  const file = mlConf?.fileDetectionSettings || {};
  const sig = mlConf?.signatureDetectionSettings || {};
  const notify = mlConf?.notificationSettings || {};
  const incident = mlConf?.incidentAPISettings || {};
  const mlRows = [
    ['Inline malware scan', enc.inlineMalwareScanEnabled],
    ['Encryption scan sensitivity', enc.sensitivity],
    ['Guest file system indexing scan', file.guestIndexScanEnabled],
    ['Indicators of compromise detection', file.detectIndicatorsOfCompromise],
    ['Automatic malware definitions update', file.autoUpdateMalwareDefinitions],
    ['Detection engine', sig.detectionEngine],
    ['Archive scanning', sig.archivesScanEnabled],
    ['Automatic signature-based scan', sig.autoSignatureBasedScanEnabled],
    ['Auto-resolve event after clean scan', sig.autoResolveEventAfterCleanScan],
    ['Email notifications', notify.sendEmailToRecipients],
    ['SNMP notifications', notify.sendSNMPNotifications],
    ['Notification recipients', notify.recipients],
    ['Quick backup on external event', incident.quickBackupOnExternalEventEnabled]
  ];
  const mlHtml = mlOk ? `
    <div class="tbl-wrap" style="margin-bottom:16px">
      <div class="tbl-title">Malware Detection Settings</div>
      <table><thead><tr><th>Setting</th><th>Configured value</th></tr></thead>
      <tbody>${mlRows.filter(([,v])=>v!==undefined && v!==null && v!=='').map(([label,value])=>
        `<tr><td>${label}</td><td>${typeof value==='boolean'?tick(value):String(value)}</td></tr>`
      ).join('') || '<tr><td colspan="2">No settings returned in the expected response groups.</td></tr>'}</tbody></table>
      <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw malware settings JSON</div>
      <div class="raw-panel">${safeJson(mlConf)}</div>
    </div>` : (mlConf?._error ? `<div class="api-note"><strong>Malware Detection Settings:</strong> ${mlConf._error}</div>` : '');

  window._allBestPractices = sorted;

  document.getElementById('security-body').innerHTML = `
    <div class="tbl-wrap" style="margin-bottom:16px">
      <div class="tbl-title">Security Summary</div>
      <table>
        <thead><tr><th style="text-align:center">Immutability</th><th style="text-align:center">Traffic Encryption</th><th style="text-align:center">Backup File Encryption</th><th style="text-align:center">Config Backup Encryption</th><th style="text-align:center">MFA Enabled</th></tr></thead>
        <tbody><tr>
          <td style="text-align:center;font-size:16px">${tick(immutable)}</td>
          <td style="text-align:center;font-size:16px">${tick(trafficEnc)}</td>
          <td style="text-align:center;font-size:16px">${jeDash.known ? `<span style="font-size:13px;font-weight:600;color:${jeDash.enc ? (jeDash.enc === jeDash.known ? 'var(--green)' : 'var(--orange)') : 'var(--red)'}">${jeDash.enc} of ${jeDash.known} jobs</span>` : tick(backupFileEnc)}</td>
          <td style="text-align:center;font-size:16px">${tick(cfgEnc)}</td>
          <td style="text-align:center;font-size:16px">${tick(mfaEnabled)}</td>
        </tr></tbody>
      </table>
    </div>
    ${mlHtml}
    ${hasErr ? `<div class="api-note"><strong>API error (securityAnalyzer):</strong> ${analyzerData._error}</div>` : ''}
    ${!hasErr && !bpList.length ? `<div class="api-note"><strong>Note:</strong> Security &amp; Compliance Analyzer has not been run yet, or returned no results.
      Run it in VBR Console → <em>Configuration → Security &amp; Compliance</em>, then reconnect.</div>` : ''}
    ${lastRunStr ? `<div style="font-size:11px;color:var(--text-dim);margin-bottom:12px">Last analyzer run: <strong style="color:var(--white)">${fmtDate(lastRunStr)}</strong></div>` : ''}
    <div class="card-grid">
      <div class="card"><div class="card-label">Violation</div><div class="card-value red">${violationCount}</div><div class="card-detail">Failed / Warning / Violation</div></div>
      <div class="card"><div class="card-label">OK</div><div class="card-value green">${okCount}</div><div class="card-detail">Passed / OK checks</div></div>
      <div class="card"><div class="card-label">Unable to Check</div><div class="card-value orange">${unableCount}</div><div class="card-detail">Analyzing, Suppressed or unknown states</div></div>
      <div class="card"><div class="card-label">OK of Total</div><div class="card-value green">${okPercent.toFixed(1)}%</div><div class="card-detail">${okCount} of ${bpList.length} checks</div></div>
    </div>
    ${sorted.length ? `
    <div class="tbl-wrap">
      <div class="tbl-title">
        <span>Best Practices <span id="sec-count" style="font-size:11px;color:var(--text-dim);font-weight:normal">(${bpList.length} checks)</span></span>
        <div style="display:flex;gap:6px;align-items:center;flex-wrap:wrap">
          <input id="sec-search" class="f-input" placeholder="Filter by name or note…" style="width:200px" oninput="filterSecurityTable()">
          <select id="sec-status" class="f-input" onchange="filterSecurityTable()">
            <option value="">All Statuses</option>
            ${['Violation','OK','Unable to Check'].map(s=>`<option value="${s}">${s}</option>`).join('')}
          </select>
          <button class="f-btn" onclick="document.getElementById('sec-search').value='';document.getElementById('sec-status').value='';filterSecurityTable()">Clear</button>
        </div>
      </div>
      <table id="sec-table">
        <thead><tr><th style="width:140px">Status</th><th>Best Practice</th><th>Note</th></tr></thead>
        <tbody id="sec-tbody">${renderSecurityRows(sorted)}</tbody>
      </table>
    </div>` : ''}
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw security JSON</div>
    <div class="raw-panel">${safeJson({securityAnalyzer:analyzerData, lastRun:lastRunData})}</div>`;
}

function securityCategory(status) {
  const v = String(status ?? '').trim().toLowerCase().replace(/[\s_-]+/g, '');
  if (['failed','failure','warning','violation','noncompliant','notcompliant','error'].includes(v)) return 'Violation';
  if (['passed','pass','success','ok','compliant','compliance'].includes(v)) return 'OK';
  return 'Unable to Check';
}

function renderSecurityRows(list) {
  const categoryStyle = category => category==='OK' ? ['✔','var(--green)','success'] : category==='Violation' ? ['✗','var(--red)','error'] : ['…','var(--orange)','warn'];
  return list.map(b=>{
    const category = securityCategory(b.status);
    const [icon,color,badge] = categoryStyle(category);
    return `<tr>
    <td style="white-space:nowrap">
      <span style="color:${color};margin-right:6px;font-size:13px">${icon}</span>
      <span class="badge badge-${badge}">${category}</span>
    </td>
    <td>${b.bestPractice||'—'}</td>
    <td style="font-size:11px;color:var(--text-dim)">${b.note||'—'}</td>
  </tr>`;
  }).join('') || '<tr><td colspan="3" style="text-align:center;color:var(--text-dim)">No results match filter</td></tr>';
}

function filterSecurityTable() {
  const txt    = (document.getElementById('sec-search')?.value||'').toLowerCase();
  const status = document.getElementById('sec-status')?.value||'';
  const all    = window._allBestPractices||[];
  const filtered = all.filter(b =>
    (!status || securityCategory(b.status) === status) &&
    (!txt || (b.bestPractice||'').toLowerCase().includes(txt) || (b.note||'').toLowerCase().includes(txt))
  );
  const tbody = document.getElementById('sec-tbody');
  if (tbody) tbody.innerHTML = renderSecurityRows(filtered);
  const lbl = document.getElementById('sec-count');
  if (lbl) lbl.textContent = filtered.length < all.length ? `(${filtered.length} of ${all.length})` : `(${all.length} checks)`;
}

// rev2 malware detection configuration (file masks, trusted extensions, IoC, YARA, detection objects)
function renderMalwareConfig() {
  const sections = [
    ['Suspicious File Masks','malwareFileMasks'],
    ['Allowed Trusted Extensions','malwareTrustedExt'],
    ['File Indicators of Compromise','malwareIoc'],
    ['YARA Rules','malwareYara'],
    ['Malware Detection Objects','malwareObjects']
  ];
  if (!sections.some(([,k])=>DATA[k]!==undefined)) return '';
  const rows = sections.map(([label,key])=>{
    const d = DATA[key];
    if (d===undefined) return '';
    if (d && d._error) return `<tr><td>${label}</td><td><span class="badge badge-warn">Unavailable</span></td><td style="font-size:11px;color:var(--text-dim)">${d._error}</td></tr>`;
    let detail = 'Settings retrieved';
    if (key === 'malwareFileMasks') {
      detail = `Suspicious masks: ${(d.suspiciousObjects||[]).length}; trusted extensions: ${(d.trustedExtensions||[]).length}; trusted paths: ${(d.trustedPaths||[]).length}`;
    } else if (key === 'malwareTrustedExt') {
      detail = `${(d.allowedExtensions||[]).length} allowed extension(s)`;
    } else {
      const n = items(d).length;
      detail = n ? `${n} item(s)` : 'Settings retrieved';
    }
    return `<tr><td>${label}</td><td><span class="badge badge-success">OK</span></td><td style="font-size:11px">${detail}</td></tr>`;
  }).join('');
  const raw = {}; sections.forEach(([,k])=>{ raw[k]=DATA[k]; });
  return `<div class="tbl-wrap"><div class="tbl-title">Malware Detection Configuration</div>
    <table><thead><tr><th>Setting</th><th>Status</th><th>Details</th></tr></thead><tbody>${rows}</tbody></table>
    <div class="raw-toggle" style="margin:8px 12px" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw configuration JSON</div>
    <div class="raw-panel" style="margin:0 12px 12px">${safeJson(raw)}</div></div>`;
}

function renderMalware() {
  const list = items(DATA.malware);
  if (!list.length) {
    document.getElementById('malware-body').innerHTML =
      `${errNote('malware')}${renderMalwareConfig()}<div class="empty"><div class="empty-icon">✔</div><div class="empty-title">No Malware Events Found</div></div>`;
    return;
  }
  const byMachine = {}, bySev = {};
  list.forEach(e => {
    const m   = (e.machine&&e.machine.displayName)||e.objectName||e.name||'Unknown';
    const sev = e.severity||e.state||'—';
    if (!byMachine[m]) byMachine[m] = { total:0, Suspicious:0, Informative:0, Other:0 };
    byMachine[m].total++;
    if (sev==='Suspicious')  byMachine[m].Suspicious++;
    else if (sev==='Informative') byMachine[m].Informative++;
    else byMachine[m].Other++;
    bySev[sev] = (bySev[sev]||0)+1;
  });
  const isSusp = s=>(s||'').toLowerCase().includes('suspicious')||s==='High'||s==='Critical';
  const machines = [...new Set(list.map(e=>(e.machine&&e.machine.displayName)||e.objectName||'—'))].sort();
  const sevList  = [...new Set(list.map(e=>e.severity||e.state||'—'))].sort();
  const dtypes   = [...new Set(list.map(e=>e.detectionType||e.type||'—'))].sort();
  const fS = 'background:var(--bg);border:1px solid var(--border);color:var(--text);font-family:inherit;font-size:12px;padding:5px 8px;border-radius:3px;outline:none';
  document.getElementById('malware-body').innerHTML = `
    ${errNote('malware')}
    ${renderMalwareConfig()}
    <div class="card-grid">
      <div class="card"><div class="card-label">Total Events</div><div class="card-value red">${list.length}</div></div>
      ${Object.entries(bySev).map(([s,c])=>`<div class="card">
        <div class="card-label">${s}</div>
        <div class="card-value ${isSusp(s)?'red':'orange'}">${c}</div>
      </div>`).join('')}
      <div class="card"><div class="card-label">Affected Machines</div><div class="card-value orange">${Object.keys(byMachine).length}</div></div>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Summary by Machine</div>
    <table><thead><tr><th>Machine</th><th>Total</th><th>Suspicious</th><th>Informative</th><th>Other</th></tr></thead>
    <tbody>${Object.entries(byMachine).sort((a,b)=>b[1].total-a[1].total).map(([m,s])=>`<tr>
      <td><strong>${m}</strong></td><td>${s.total}</td>
      <td><span style="color:var(--orange)">${s.Suspicious}</span></td>
      <td>${s.Informative}</td>
      <td>${s.Other||0}</td>
    </tr>`).join('')}
    </tbody></table></div>
    <div style="display:flex;gap:8px;margin-bottom:10px;align-items:center;flex-wrap:wrap">
      <input id="mf-machine" placeholder="Filter by machine…" style="${fS};width:200px" oninput="filterMalwareTable()">
      <select id="mf-sev" onchange="filterMalwareTable()" style="${fS}">
        <option value="">All Severities</option>${sevList.map(s=>`<option value="${s}">${s}</option>`).join('')}
      </select>
      <select id="mf-dtype" onchange="filterMalwareTable()" style="${fS}">
        <option value="">All Detection Types</option>${dtypes.map(d=>`<option value="${d}">${d}</option>`).join('')}
      </select>
    </div>
    <div class="tbl-wrap"><div class="tbl-title">Malware Events (${list.length})</div>
    <table id="malware-table"><thead><tr><th>Machine</th><th>Object</th><th>Severity</th><th>Detection Type</th><th>Detected</th><th>Details</th></tr></thead>
    <tbody>${list.map(e=>{
      const machine = (e.machine&&e.machine.displayName)||e.objectName||e.name||'—';
      const sev     = e.severity||e.state||'—';
      const dtype   = e.detectionType||e.type||'—';
      const dt      = e.detectionTimeUtc||e.detectedDateTime||e.detectionTime||e.creationTime||'';
      const det     = (e.details||'').substring(0,80);
      return `<tr data-machine="${machine.toLowerCase()}" data-sev="${sev}" data-dtype="${dtype}">
        <td>${machine}</td>
        <td style="font-size:11px">${e.objectName||e.name||'—'}</td>
        <td><span class="badge badge-${isSusp(sev)?'error':'warn'}">${sev}</span></td>
        <td style="font-size:11px">${dtype}</td>
        <td style="font-size:11px">${fmtDate(dt)}</td>
        <td style="font-size:10px;color:var(--text-dim);max-width:250px;overflow:hidden;text-overflow:ellipsis" title="${(e.details||'').replace(/"/g,"'")}">${det||'—'}</td>
      </tr>`;
    }).join('')}
    </tbody></table></div>`;
}

function filterMalwareTable() {
  const machine = (document.getElementById('mf-machine').value||'').toLowerCase();
  const sev     = document.getElementById('mf-sev').value;
  const dtype   = document.getElementById('mf-dtype').value;
  document.querySelectorAll('#malware-table tbody tr').forEach(row => {
    row.style.display = (!machine||row.dataset.machine.includes(machine))&&(!sev||row.dataset.sev===sev)&&(!dtype||row.dataset.dtype===dtype)?'':'none';
  });
}

function renderLicense() {
  const lic = (DATA.license&&!DATA.license._error) ? DATA.license : {};
  const inst = lic.instanceLicenseSummary||{};
  const sock = lic.socketLicenseSummary||{};
  const instanceRows = items(DATA.licenseInstances);
  const capacityRows = items(DATA.licenseCapacity);
  const socketRows = items(DATA.licenseSockets);
  const objectSummary = Array.isArray(inst.objects) ? inst.objects : [];
  const workloadSummary = Array.isArray(inst.workload) ? inst.workload : [];
  const exp = inst.expirationDate||sock.expirationDate||lic.expirationDate;
  const supExp = inst.supportExpirationDate||sock.supportExpirationDate||lic.supportExpirationDate;
  const daysLeft = exp ? Math.round((new Date(exp)-new Date())/86400000) : null;
  const dc = daysLeft!==null ? (daysLeft<30?'red':daysLeft<90?'orange':'green') : '';
  const val = v => (v===null||v===undefined||v==='') ? '—' : v;
  const detailTable = (title, headers, rows, emptyText) => `
    <div class="tbl-wrap" style="margin-top:14px">
      <div class="tbl-title">${title}</div>
      ${rows.length ? `<div class="table-scroll"><table><thead><tr>${headers.map(h=>`<th>${h}</th>`).join('')}</tr></thead><tbody>${rows.join('')}</tbody></table></div>`
        : `<div class="empty" style="padding:18px"><div class="empty-title">${emptyText}</div></div>`}
    </div>`;
  const objectRows = objectSummary.map(o=>`<tr><td>${val(o.type)}</td><td>${val(o.count)}</td><td>${val(o.multiplier)}</td><td>${val(o.usedInstancesNumber)}</td></tr>`);
  const workloadRows = workloadSummary.map(w=>`<tr><td>${val(w.type)}</td><td>${val(w.name||w.platformName)}</td><td>${val(w.usedInstancesNumber)}</td></tr>`);
  const instanceDetailRows = instanceRows.map(x=>`<tr><td>${val(x.name)}</td><td>${val(x.hostName)}</td><td>${val(x.platformType)}</td><td>${val(x.type)}</td><td>${val(x.usedInstancesNumber)}</td><td>${x.canBeRevoked===true?'Yes':x.canBeRevoked===false?'No':'—'}</td></tr>`);
  const capacityDetailRows = capacityRows.map(x=>`<tr><td>${val(x.name)}</td><td>${val(x.type)}</td><td>${val(x.usedCapacityTb)}</td></tr>`);
  const socketDetailRows = socketRows.map(x=>`<tr><td>${val(x.name)}</td><td>${val(x.hostName)}</td><td>${val(x.type)}</td><td>${val(x.socketsNumber)}</td><td>${val(x.coresNumber)}</td></tr>`);
  document.getElementById('license-body').innerHTML = `
    ${errNote('license')}
    <div class="overview-grid">
      <div><div class="tbl-wrap"><div class="tbl-title">License Details</div><div class="info-kv" style="padding:12px">
        ${kv('Licensed To', lic.licensedTo||lic.company||'—')}${kv('Edition', lic.edition||'—')}${kv('Status', lic.status||lic.licenseStatus||'—')}
        ${kv('Type', lic.type||lic.licenseType||'—')}${kv('Package', inst.package||'—')}${kv('Auto Update', tick(lic.autoUpdateEnabled))}${kv('Cloud Connect', tick(lic.cloudConnectEnabled))}
      </div></div></div>
      <div><div class="tbl-wrap"><div class="tbl-title">Usage &amp; Expiry</div><div class="info-kv" style="padding:12px">
        ${kv('Licensed Inst.', inst.licensedInstancesNumber??lic.licensedInstancesCount??lic.instances?.licensed??'—')}
        ${kv('Used Inst.', inst.usedInstancesNumber??lic.usedInstancesCount??lic.instances?.used??'—')}
        ${kv('New Inst.', inst.newInstancesNumber??lic.newInstancesCount??'—')}${kv('Rental Inst.', inst.rentalInstancesNumber??lic.rentalInstancesCount??lic.instances?.rental??'—')}
        ${kv('Expiry', exp?`<span class="${dc}">${fmtDate(exp)} (${daysLeft}d)</span>`:'—')}${kv('Support Expiry', fmtDate(supExp))}${kv('Proactive Support', tick(lic.proactiveSupportEnabled))}
      </div></div></div>
    </div>
    ${detailTable('Licensed Object Summary', ['Workload Type','Objects','Multiplier','Used Instances'], objectRows, 'Object-level license summary was not returned by the License API.')}
    ${detailTable('Licensed Workload Summary', ['License Type','Workload','Used Instances'], workloadRows, 'Workload-level license summary was not returned by the License API.')}
    ${socketRows.length ? `<div class="tbl-wrap" style="margin-top:14px">
      <div class="tbl-title">Socket Usage</div>
      <div class="info-kv" style="padding:12px">
        ${kv('Hosts', socketRows.length)}
        ${kv('Used Sockets', socketRows.reduce((n,x)=>n+(Number(x.socketsNumber)||0),0))}
        ${kv('Used Cores', socketRows.reduce((n,x)=>n+(Number(x.coresNumber)||0),0))}
      </div>
      ${socketDetailRows.length ? `<div class="table-scroll"><table><thead><tr>${['Name','Host Name','License Type','Sockets','Cores'].map(h=>`<th>${h}</th>`).join('')}</tr></thead><tbody>${socketDetailRows.join('')}</tbody></table></div>` : ''}
    </div>` : ''}
    <div class="raw-toggle" onclick="this.nextElementSibling.style.display=this.nextElementSibling.style.display==='block'?'none':'block'">&#9658; Show raw API response</div>
    <div class="raw-panel">${safeJson({license:lic,licenseInstances:DATA.licenseInstances,licenseCapacity:DATA.licenseCapacity,licenseSockets:DATA.licenseSockets})}</div>`;
}
function exportRawApiData() {
  const keys = Object.keys(DATA || {});
  if (!keys.length) {
    alert('No API data is available. Connect to VBR and collect data first.');
    return;
  }
  try {
    // Export the collected endpoint responses, not the UI-rendered tables.
    // Remove any accidental authentication/secret fields before creating a shareable debug file.
    const redactSensitive = (value) => {
      if (Array.isArray(value)) return value.map(redactSensitive);
      if (value && typeof value === 'object') {
        const clean = {};
        for (const [key, item] of Object.entries(value)) {
          if (/(password|passwd|secret|access.?key|secret.?key|private.?key|token|authorization|bearer|client.?secret|connection.?string)/i.test(key)) {
            clean[key] = '[REDACTED]';
          } else {
            clean[key] = redactSensitive(item);
          }
        }
        return clean;
      }
      return value;
    };
    const payload = {
      exportType: 'VeeamScope Logs (VBR REST API data)',
      version: 'Rev66',
      exportedAtUtc: new Date().toISOString(),
      server: reportServerName(),
      endpointCount: keys.length,
      note: 'Raw API response data. Authentication and secret-like fields are redacted where detected.',
      data: (() => {
        // Keep the log small: identical responses are stored once, long session lists are cut to the newest 200.
        const out = {}, seen = {};
        for (const k of keys) {
          let v = DATA[k];
          if ((k === 'sessions' || k === 'taskSessions') && v && Array.isArray(v.data) && v.data.length > 200) v = Object.assign({}, v, { data: v.data.slice(0, 200), _note: `newest 200 of ${v.data.length} rows kept in the log` });
          const j = JSON.stringify(v);
          if (j && j.length > 2000 && seen[j]) { out[k] = { _sameAs: seen[j] }; continue; }
          if (j) seen[j] = k;
          out[k] = redactSensitive(v);
        }
        return out;
      })()
    };
    const text = JSON.stringify(payload, null, 1);
    const blob = new Blob([text], { type: 'text/plain;charset=utf-8' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    const safeServer = String(payload.server).replace(/[^a-z0-9_-]+/gi, '_') || 'VBR_Server';
    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    a.href = url;
    a.download = `VeeamScope_${safeServer}_Logs_Rev66_${stamp}.txt`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 30000);
  } catch (e) {
    console.error('Raw API export failed:', e);
    alert('Could not export logs: ' + e.message);
  }
}

function renderDebug() {
  const keys = Object.keys(DATA);
  if (!keys.length) return;
  document.getElementById('debug-body').innerHTML = keys.map(k=>`
    <div class="tbl-wrap" style="margin-bottom:12px">
      <div class="tbl-title" style="cursor:pointer" onclick="expandDebugKey(this,'${k}')">
        <span>&#9658; ${k}</span>
        <span style="font-size:10px;color:var(--text-dim);font-weight:normal" id="dbg-size-${k}">click to expand</span>
      </div>
      <div class="raw-panel" id="dbg-panel-${k}" style="display:none"></div>
    </div>`).join('');
}
function expandDebugKey(titleEl, k) {
  const panel = document.getElementById('dbg-panel-'+k);
  const sizeEl = document.getElementById('dbg-size-'+k);
  if (!panel) return;
  if (panel.style.display === 'block') { panel.style.display='none'; titleEl.querySelector('span').textContent='▶ '+k; return; }
  if (!panel.dataset.loaded) {
    const json = safeJson(DATA[k]);
    panel.textContent = json;
    panel.dataset.loaded = '1';
    sizeEl.textContent = json.length.toLocaleString()+' chars';
  }
  panel.style.display = 'block';
  titleEl.querySelector('span').textContent='▼ '+k;
}
function exportFullDashboard() {
  if (!Object.keys(DATA).length || !DATA.sessions) {
    alert('Please connect to VBR and load the dashboard data before exporting.');
    return;
  }

  try {
    const clone = document.documentElement.cloneNode(true);

    // The exported top bar is read-only. Keep only the theme switch as an active control.
    // Replace connection fields and refresh/print/export controls with a static snapshot summary.
    const exportedAt = fmtDate(new Date());
    const exportServer = (DATA.serverInfo && DATA.serverInfo.name) || document.getElementById('inp-host')?.value || 'VBR Server';
    const exportApiVersion = DATA._apiVersion || '—';
    const topbar = clone.querySelector('.topbar');
    if (topbar) {
      const creds = topbar.querySelector('.creds');
      if (creds) {
        creds.innerHTML = `
          <div class="export-static-info">
            <span><strong>Server</strong> ${String(exportServer).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}</span>
            <span><strong>VBR REST API</strong> ${String(exportApiVersion).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}</span>
            <span><strong>Exported</strong> ${exportedAt}</span>
            <span class="export-readonly-label">OFFLINE SNAPSHOT · READ ONLY</span>
          </div>`;
      }
      topbar.querySelectorAll('#btn-auto,#sel-interval,#btn-export-pdf,#btn-export-html,#btn-export-pptx').forEach(el=>el.remove());
      clone.querySelectorAll('.vs-toast').forEach(el=>el.remove());
      const themeButton = topbar.querySelector('#btn-theme');
      if (themeButton) {
        themeButton.disabled = false;
        themeButton.title = 'Switch exported dashboard theme';
      }
      // Remove any remaining controls except the theme button.
      topbar.querySelectorAll('input,select,button').forEach(el=>{
        if (el.id !== 'btn-theme') el.remove();
      });
    }

    // Snapshot current data into the HTML. It remains available for Raw API JSON and UI helpers.
    const snapshot = JSON.stringify(DATA)
      .replace(/</g, '\\u003c')
      .replace(/>/g, '\\u003e')
      .replace(/&/g, '\\u0026')
      .replace(/\u2028/g, '\\u2028')
      .replace(/\u2029/g, '\\u2029');

    const bootstrap = clone.ownerDocument.createElement('script');
    bootstrap.id = 'veeamscope-export-data';
    bootstrap.textContent = 'window.__VEEAMSCOPE_EXPORT_DATA__=' + snapshot + ';';
    clone.querySelector('head').appendChild(bootstrap);

    // Export theme and current section selection.
    if (document.body.classList.contains('light')) clone.querySelector('body').classList.add('light');
    const activeSection = document.querySelector('.section.active')?.id;
    if (activeSection) {
      clone.querySelectorAll('.section').forEach(el => el.classList.toggle('active', el.id === activeSection));
      const activeNav = activeSection.replace(/^sec-/, 'nav-');
      clone.querySelectorAll('.nav-item').forEach(el => el.classList.toggle('active', el.id === activeNav));
    }

    // Add offline/export metadata.
    const meta = clone.ownerDocument.createElement('meta');
    meta.name = 'veeamscope-export';
    meta.content = 'VeeamScope Rev66 standalone dashboard snapshot';
    clone.querySelector('head').appendChild(meta);
    const exportStyle = clone.ownerDocument.createElement('style');
    exportStyle.textContent = `
      .export-static-info{display:flex;align-items:center;gap:18px;flex-wrap:wrap;flex:1;min-width:260px;font:11px 'Inter',sans-serif;color:var(--text-dim)}
      .export-static-info strong{color:var(--text);font-weight:700;margin-right:4px}
      .export-readonly-label{color:var(--green);font-size:9px;font-weight:800;letter-spacing:1px;border:1px solid var(--green);border-radius:4px;padding:4px 7px}
      #btn-theme{margin-left:auto}
    `;
    clone.querySelector('head').appendChild(exportStyle);

    const html = '<!DOCTYPE html>\n' + clone.outerHTML;
    const blob = new Blob([html], {type:'text/html;charset=utf-8'});
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    const server = (DATA.serverInfo && DATA.serverInfo.name) || 'VBR-Server';
    const safeServer = String(server).replace(/[^a-z0-9_-]+/gi,'_').replace(/^_+|_+$/g,'') || 'VBR-Server';
    const stamp = new Date().toISOString().replace(/[:.]/g,'-').replace('T','_').replace('Z','');
    a.href = url;
    a.download = 'VeeamScope_' + safeServer + '_' + stamp + '.html';
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 30000);
  } catch (e) {
    console.error('VeeamScope export failed:', e);
    alert('Could not export the dashboard: ' + e.message);
  }
}

// ── Shared report model (PowerPoint + PDF exports use the same content) ─────
function reportText(v, fallback = '—') {
  if (v === null || v === undefined || v === '') return fallback;
  if (Array.isArray(v)) return v.map(x => reportText(x, '')).filter(Boolean).join(', ') || fallback;
  if (typeof v === 'object') {
    for (const k of ['result', 'name', 'displayName', 'type', 'value', 'status']) {
      if (v[k] !== undefined && v[k] !== null && typeof v[k] !== 'object') return String(v[k]);
    }
    return fallback;
  }
  return String(v);
}

function reportHuman(v) { const t = reportText(v, '—'); const nn = t !== '—' && typeof NICE_NAMES !== 'undefined' ? NICE_NAMES[t.toLowerCase()] : null; if (nn) return nn; return t === '—' ? t : t.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2').replace(/\bV Sphere\b/g, 'vSphere').replace(/\bV Mware\b/g, 'VMware').replace(/\bNAS\b/g, 'NAS').replace(/\bHyper V\b/g, 'Hyper-V').replace(/\bVi\b/g, 'VMware').replace(/\bHv\b/g, 'Hyper-V').replace(/\bEntra ID Tenant\b/g, 'Entra ID'); }

function reportJobPlatform(j) {
  const p = reportText(j.platform || j.platformName || '', '');
  if (p && p !== '—') return p;
  const t = String(j.type || j.jobType || j.sessionType || '').toLowerCase();
  if (/vsphere|vmware/.test(t)) return 'VMware vSphere';
  if (/hyperv/.test(t)) return 'Hyper-V';
  if (/windowsagent|windowsphysical/.test(t)) return 'Windows Agent';
  if (/linuxagent|linuxphysical/.test(t)) return 'Linux Agent';
  if (/agent|endpoint/.test(t)) return 'Agent';
  if (/proxmox/.test(t)) return 'Proxmox VE';
  if (/nutanix/.test(t)) return 'Nutanix AHV';
  if (/entra/.test(t)) return 'Microsoft Entra ID';
  if (/objectstorage/.test(t)) return 'Object Storage';
  if (/file|nas|unstructured/.test(t)) return 'File Share / NAS';
  if (/azure/.test(t)) return 'Microsoft Azure';
  if (/aws|amazon/.test(t)) return 'AWS';
  if (/google|gcp/.test(t)) return 'Google Cloud';
  return '—';
}

const REPORT_MONTHS = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
function reportDate(v) { if (!v) return '—'; const d = v instanceof Date ? v : new Date(v); if (isNaN(d)) return String(v); return `${String(d.getDate()).padStart(2, '0')} ${REPORT_MONTHS[d.getMonth()]} ${d.getFullYear()}`; }
function reportDateTime(v) { if (!v) return '—'; const d = v instanceof Date ? v : new Date(v); if (isNaN(d)) return String(v); return `${reportDate(d)} ${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`; }
function reportIsoDate(d = new Date()) { return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; }
function reportAge(hours) { if (hours === null || hours === undefined) return '—'; if (hours < 1) return '< 1 h'; if (hours < 48) return Math.round(hours) + ' h'; return Math.round(hours / 24) + ' days'; }

function buildHealthModel(details = {}) {
  const L = v => items(v);
  const lc = v => String(v || '').toLowerCase();
  const pct = (a, b) => b > 0 ? Math.round(a / b * 1000) / 10 : null;
  const fdt = s => reportDateTime(s);
  const fbytes = b => { if (!b || b <= 0) return '—'; const u = ['B','KB','MB','GB','TB','PB']; let i = 0; while (b >= 1024 && i < u.length - 1) { b /= 1024; i++; } return b.toFixed(b >= 100 ? 0 : 1) + ' ' + u[i]; };
  const tone = (v, t) => ({ v: String(v), tone: t });
  const resultTone = r => { const x = lc(r); return x === 'success' ? 'good' : x === 'warning' ? 'warn' : x === 'failed' ? 'bad' : 'muted'; };

  const si = DATA.serverInfo && !DATA.serverInfo._error ? DATA.serverInfo : {};
  const server = si.name || document.getElementById('inp-host')?.value || 'VBR Server';
  const lic = DATA.license && !DATA.license._error ? DATA.license : {};
  const inst = lic.instanceLicenseSummary || {};
  const cb = DATA.configBackup && !DATA.configBackup._error ? DATA.configBackup : {};
  const sessions = L(DATA.sessions), jobs = derivedJobs(), repos = L(DATA.repos), sobr = L(DATA.sobr), sobrDetails = L(DATA.sobrDetails);
  const proxies = L(DATA.proxies), wan = L(DATA.wanAccelerators), managed = L(DATA.managed), objects = L(DATA.backupObjects);
  const backups = L(DATA.backups), points = L(DATA.restorePoints), replicas = L(DATA.replicas), malware = L(DATA.malware);
  const bp = L(DATA.securityAnalyzer), users = L(DATA.securityUsers), exclusions = L(DATA.globalExclusions);
  const credCount = L(DATA.credentials).length + L(DATA.cloudCredentials).length;
  const cert = DATA.serverCertificate && !DATA.serverCertificate._error ? DATA.serverCertificate : null;
  const certExp = cert ? (cert.validBy || cert.validTo || cert.notAfter || cert.expirationDate) : null;
  const certDays = certExp && !isNaN(new Date(certExp)) ? Math.floor((new Date(certExp) - Date.now()) / 86400000) : null;
  const mountRaw = DATA.mountServers;
  const mounts = mountRaw && !mountRaw._error ? L(mountRaw) : [];
  const agentGroups = DATA.agentProtectionGroups && !DATA.agentProtectionGroups._error ? L(DATA.agentProtectionGroups) : [];
  const agentEntities = DATA.agentEntities && !DATA.agentEntities._error ? L(DATA.agentEntities).filter(e => !e.type || /computer/i.test(e.type)) : [];
  const sessionLogs = {}; L(DATA.sessionLogs).forEach(x => { if (x.sessionId) sessionLogs[x.sessionId] = x.records || []; });

  // ── Backup sessions (data-protection only; system tasks such as rescans and retention are excluded) ──
  const PROT_RE = /^(BackupJob|BackupCopyJob|ReplicaJob|AgentBackup|AgentPolicy|EndpointBackup|CopyBackup|PlatformBackupJob|PlatformSnapshotJob|PlatformSnapshotCopyJob|UnstructuredDataBackupCopy|ArchiveBackup|SqlLogBackup|OracleLogBackup|PostgreSqlLogBackup)$/i;
  const sessResult = s => reportText(s.result ?? s.state, 'Unknown');
  const sessTime = s => s.endTime || s.creationTime || s.startTime;
  const baseName = s => String(s.name || s.jobName || 'Session').replace(/\s*\((Incremental|Full|Synthetic Full|Active Full|Transform|Retry\s*\d*)\)\s*$/i, '').trim();
  const SS = DATA.sessionSummary && !DATA.sessionSummary._error && Number.isFinite(Number(DATA.sessionSummary.count)) ? DATA.sessionSummary : null;
  const protSessions = sessions.filter(s => PROT_RE.test(String(s.sessionType || s.type || '')));
  let sOk, sWarn, sFail, perJobRows, problemSessions, sessCount, sessWindow, sessNote, dayTotals = {}, chartStart;
  const today = new Date(); today.setHours(0, 0, 0, 0);
  const dayKey = d => reportIsoDate(d);
  if (SS) {
    sOk = Number(SS.success) || 0; sWarn = Number(SS.warning) || 0; sFail = Number(SS.failed) || 0; sessCount = Number(SS.count) || 0;
    perJobRows = L(SS.perJob).map(e => ({ name: e.name || '—', type: e.type || '—', total: +e.total || 0, ok: +e.ok || 0, warn: +e.warn || 0, fail: +e.fail || 0, last: e.last ? new Date(e.last) : null, lastResult: e.lastResult || '—', avgDur: e.avgDur ?? null, lastDur: e.lastDur ?? null, runs: +e.runs || 0 }));
    problemSessions = L(SS.problems);
    L(SS.daily).forEach(d => { dayTotals[d.date] = { ok: +d.ok || 0, warn: +d.warn || 0, fail: +d.fail || 0 }; });
    chartStart = new Date(today); chartStart.setDate(chartStart.getDate() - 29);
    sessWindow = `Last 30 days (${reportDate(chartStart)} – ${reportDate(today)})`;
    sessNote = `Backup session statistics cover all ${sessCount.toLocaleString('en-US')} data-protection sessions of the last 30 days${SS.truncated ? ' (capped at 20,000 — the oldest days may be incomplete)' : ''}. System tasks (rescans, retention, configuration resynchronisation) are excluded.`;
  } else {
    const count = r => protSessions.filter(s => lc(sessResult(s)) === r).length;
    sOk = count('success'); sWarn = count('warning'); sFail = count('failed'); sessCount = protSessions.length;
    const perJob = {};
    protSessions.forEach(s => {
      const k = baseName(s);
      const e = perJob[k] || (perJob[k] = { name: k, type: s.sessionType || s.type || '—', total: 0, ok: 0, warn: 0, fail: 0, last: null, lastResult: '—' });
      e.total++;
      const r = lc(sessResult(s));
      if (r === 'success') e.ok++; else if (r === 'warning') e.warn++; else if (r === 'failed') e.fail++;
      const t = new Date(sessTime(s));
      const st = new Date(s.creationTime || s.startTime), en = new Date(s.endTime);
      const dur = !isNaN(st) && !isNaN(en) && en > st && /^(success|warning|failed)$/.test(r) ? (en - st) / 1000 : null;
      if (dur !== null) { e._ds = (e._ds || 0) + dur; e.runs = (e.runs || 0) + 1; }
      if (!isNaN(t) && (!e.last || t > e.last)) { e.last = t; e.lastResult = sessResult(s); e.lastDur = dur; }
    });
    perJobRows = Object.values(perJob).map(e => Object.assign(e, { avgDur: e.runs ? Math.round(e._ds / e.runs) : null, lastDur: e.lastDur ?? null, runs: e.runs || 0 }));
    problemSessions = protSessions.filter(s => /^(warning|failed)$/i.test(sessResult(s))).sort((a, b) => new Date(sessTime(b)) - new Date(sessTime(a))).slice(0, 100);
    protSessions.forEach(x => { const t = new Date(x.creationTime || x.startTime); if (isNaN(t)) return; const k = dayKey(t); const e = dayTotals[k] || (dayTotals[k] = { ok: 0, warn: 0, fail: 0 }); const r = lc(sessResult(x)); if (r === 'success') e.ok++; else if (r === 'warning') e.warn++; else if (r === 'failed') e.fail++; });
    const dts = protSessions.map(s => new Date(s.creationTime || s.startTime)).filter(d => !isNaN(d)).sort((a, b) => a - b);
    const min30 = new Date(today); min30.setDate(min30.getDate() - 29);
    chartStart = dts.length && dts[0] > min30 ? new Date(dts[0]) : min30; chartStart.setHours(0, 0, 0, 0);
    if ((today - chartStart) / 86400000 < 6) { chartStart = new Date(today); chartStart.setDate(chartStart.getDate() - 6); }
    sessWindow = dts.length ? `${reportDate(dts[0])} – ${reportDate(dts[dts.length - 1])}` : 'Not reported';
    sessNote = `Backup session statistics cover the ${sessCount} data-protection sessions among the ${sessions.length} most recent sessions returned (${sessWindow}); the 30-day summary was not available.`;
  }
  // Backup copy jobs report one session per workload ("Copy Job\vm") and agent policies one per
  // computer ("Policy - 192.168.2.10"); fold those into the parent job.
  {
    const known = new Set(jobs.map(j => lc(j.name)));
    const knownAll = new Set([...known, ...perJobRows.map(e => lc(e.name))]);
    const parentOf = name => {
      const str = String(name || '');
      if (known.has(lc(str))) return null;
      let best = null, m; const re = /\\| - /g;
      while ((m = re.exec(str))) {
        const pre = str.slice(0, m.index), rest = str.slice(m.index + m[0].length);
        if (m[0] === ' - ' ? (knownAll.has(lc(pre)) && /^[^\s]+$/.test(rest)) : knownAll.has(lc(pre))) best = pre;
      }
      return best;
    };
    const byName = {};
    perJobRows.forEach(e => {
      const parent = parentOf(e.name);
      const key = lc(parent || e.name);
      const t = byName[key];
      if (!t) { byName[key] = Object.assign({}, e, { name: parent || e.name, _ds: e.avgDur && e.runs ? e.avgDur * e.runs : 0 }); return; }
      t.total += e.total; t.ok += e.ok; t.warn += e.warn; t.fail += e.fail;
      if (e.avgDur && e.runs) { t._ds = (t._ds || 0) + e.avgDur * e.runs; t.runs = (t.runs || 0) + e.runs; t.avgDur = Math.round(t._ds / t.runs); }
      if (e.last && (!t.last || e.last > t.last)) { t.last = e.last; t.lastResult = e.lastResult; t.lastDur = e.lastDur; }
    });
    perJobRows = Object.values(byName);
    // A job that is gone from the job list and has not run for 2+ days was most likely deleted.
    // Measured against the newest session in the data, so an older snapshot viewed later gives the same answer.
    // Standalone agent jobs (EndpointBackup) are never in the VBR job list, so they are not treated as deleted.
    const refTime = Math.max(0, ...perJobRows.map(e => new Date(e.last || 0).getTime()).filter(Number.isFinite));
    perJobRows.forEach(e => { e.deleted = known.size > 0 && !known.has(lc(e.name)) && !/endpoint/i.test(String(e.type || '')) && !!e.last && (refTime - new Date(e.last).getTime()) > 2 * 86400000; });
  }
  perJobRows.sort((a, b) => (b.fail - a.fail) || (b.warn - a.warn) || (b.total - a.total));
  perJobRows.forEach(e => { if (/^none$/i.test(String(e.lastResult))) e.lastResult = 'Running'; });
  // Group repeated failures (same job, result and message) so one broken job does not fill the table.
  const problemGroups = [];
  problemSessions.forEach(s => {
    const recs = (sessionLogs[s.id] || []).filter(r => r.title);
    const msgRaw = String(s.result?.message || '').replace(/\s+/g, ' ').trim();
    const step = recs.length ? recs.map(r => r.title).slice(0, 2).join(' · ') : '';
    const msg = [step, msgRaw].filter(Boolean).join(' — ');
    const name = baseName(s), result = sessResult(s), key = lc(name) + '|' + lc(result) + '|' + lc(msgRaw);
    const g = problemGroups.find(x => x.key === key);
    if (g) { g.count++; if (new Date(sessTime(s)) > new Date(g.latest)) g.latest = sessTime(s); }
    else problemGroups.push({ key, name, result, msg, count: 1, latest: sessTime(s) });
  });
  problemGroups.sort((a, b) => new Date(b.latest) - new Date(a.latest));
  problemGroups.splice(15);
  { const del = new Set(perJobRows.filter(e => e.deleted).map(e => lc(e.name))); problemGroups.forEach(g => { g.jobName = g.name; if (del.has(lc(g.name))) g.name = `${g.name} (deleted)`; }); }
  const sDone = sOk + sWarn + sFail;
  const successRate = pct(sOk, sDone);

  // ── Repositories ──
  const states = L(DATA.repoStates); const stateMap = {}; states.forEach(s => { if (s.id) stateMap[s.id] = s; });
  const repoImmutable = r => !!(r.bucket?.immutability?.isEnabled || r.isImmutabilityEnabled || r.repository?.isImmutabilityEnabled || r.repository?.makeRecentBackupsImmutable || r.makeRecentBackupsImmutable);
  const repoRows = repos.map(r => {
    const m = Object.assign({}, r, { _state: stateMap[r.id] || {} });
    let cap = 0, free = 0; try { ({ cap, free } = repoBytes(m)); } catch (e) {}
    const st = m._state, rp = r.repository || {};
    const freeKnown = [st.freeGB, st.freeSpaceGB, st.usedSpaceGB, r.freeSpaceGB, rp.freeSpaceGB, r.freeSpaceGb, r.usedSpaceGB, rp.usedSpaceGB, r.freeSpace, rp.freeSpace, r.availableSize].some(x => x !== undefined && x !== null);
    let gw = ''; try { const g = repoGatewayInfo(m); gw = reportText(g.gateway, ''); if (/not |n\/a|applicable/i.test(gw)) gw = ''; } catch (e) {}
    const host = r.hostName || r.host?.name || r.server?.name || m._state.hostName || '';
    if (!freeKnown) free = 0;
    const objStore = /s3|azure|amazon|google|wasabi|ibm|objectstorage|vault|cloud/i.test(String(r.type || ''));
    const used = !objStore && cap > 0 && freeKnown ? Math.round((cap - free) / cap * 100) : null;
    return { objStore, name: r.name || 'Repository', type: (typeof repoTypeName === 'function' ? repoTypeName(r.type) : reportHuman(r.type)) || '—', rawType: String(r.type || ''), host: host || gw || '—', cap, free, freeKnown, used, immutable: repoImmutable(r) };
  });
  const isObjRow = r => /s3|azure|amazon|google|wasabi|ibm|objectstorage|vault|cloud/i.test(r.rawType);
  const capRows = repoRows.filter(r => r.cap > 0 && r.freeKnown && !isObjRow(r));
  const objRepoCount = repoRows.filter(isObjRow).length;
  const capTotal = capRows.reduce((n, r) => n + r.cap, 0), freeTotal = capRows.reduce((n, r) => n + r.free, 0);
  const capUsedPct = capTotal > 0 ? Math.round((capTotal - freeTotal) / capTotal * 100) : null;
  const offsiteRepo = repoRows.some(r => /s3|azure|amazon|google|wasabi|ibm|cloud|vault|objectstorage/i.test(r.rawType));
  const copyJobs = jobs.filter(j => /copy/i.test(String(j.type || j.jobType || ''))).length;

  // ── Security posture ──
  const trData = DATA.trafficRules;
  const trArr = trData && !trData._error ? (Array.isArray(trData) ? trData : trData.rules || trData.trafficRules || L(trData)) : [];
  const trafficEnc = !!(trData?.isEncryptionEnabled || trArr.some(r => r.encryptionEnabled));
  const cfgEnabled = cb.isEnabled === true ? true : cb.isEnabled === false ? false : null;
  const cfgEnc = !!(cb.encryption?.isEnabled || cb.isEncrypted);
  const cfgLast = cb.lastSuccessfulBackup?.lastSuccessfulTime || cb.lastSuccessfulTime || null;
  const cfgAgeDays = cfgLast ? Math.floor((Date.now() - new Date(cfgLast)) / 86400000) : null;
  const mfaRaw = DATA.securitySettings?.mfaEnabled ?? (DATA.mfa && !DATA.mfa._error ? (DATA.mfa.mfaEnabled ?? DATA.mfa.isEnabled ?? DATA.mfa.enabled) : undefined);
  const mfa = mfaRaw === true ? true : mfaRaw === false ? false : null;
  const immutableAny = repoRows.some(r => r.immutable);
  const je = jobEncCount();
  const backupEnc = objects.some(o => o.isEncrypted || o.encryption?.isEnabled) || backups.some(b => b.isEncrypted || b.encryption?.isEnabled) || je.enc > 0;
  const encText = je.known ? `${je.enc} of ${je.known} jobs` : (backupEnc ? 'Detected' : 'Not detected');
  // VBR 13 reports OK / Violation / UnableToCheck; older builds Passed / Warning / Failed.
  const bpNorm = b => String(b.status ?? '').trim().toLowerCase().replace(/[\s_-]+/g, '');
  const bpFail = bp.filter(b => ['failed', 'failure', 'violation', 'noncompliant', 'notcompliant', 'error'].includes(bpNorm(b)));
  const bpWarn = bp.filter(b => bpNorm(b) === 'warning');
  const bpPass = bp.filter(b => ['passed', 'pass', 'success', 'ok', 'compliant'].includes(bpNorm(b)));
  const bpUnk = bp.filter(b => !bpFail.includes(b) && !bpWarn.includes(b) && !bpPass.includes(b));

  // ── License ──
  const exp = inst.expirationDate || (lic.socketLicenseSummary || {}).expirationDate || lic.expirationDate;
  const daysLeft = exp ? Math.round((new Date(exp) - new Date()) / 86400000) : null;
  const instUsed = Number(inst.usedInstancesNumber), instLic = Number(inst.licensedInstancesNumber);
  const instPct = instLic > 0 && !isNaN(instUsed) ? Math.round(instUsed / instLic * 100) : null;

  // ── Workloads ──
  const uniq = rows => new Set(rows.map(o => o.objectId || o.computerId || o.name || o.id).filter(Boolean).map(x => lc(x))).size;
  const byPlat = re => objects.filter(o => re.test(o.platformName || ''));
  const workloads = [
    ['VMware VMs', uniq(byPlat(/^(vmware|vi|vsphere)$/i))],
    ['Hyper-V VMs', uniq(byPlat(/^(hyperv|hv)$/i))],
    ['Physical / Agents', uniq(byPlat(/^(windowsphysical|linuxphysical|linuxphysicalppc|agent)$/i))],
    ['File shares / NAS', uniq(byPlat(/^unstructureddata$/i))],
    ['Proxmox VE', uniq(byPlat(/^proxmox$/i))],
    ['Nutanix AHV', uniq(byPlat(/^nutanix$/i))],
    ['Entra ID tenants', L(DATA.inventoryEntra).length]
  ];
  const protectedTotal = uniq(objects);
  const nasJobInv = L(DATA.jobInventory).filter(j => /^FileBackup$/i.test(j.type || ''));
  const nasIds = new Set(nasJobInv.flatMap(j => (j.objects || []).map(o => lc(o.fileServerId)).filter(Boolean)));
  const nasRows = L(DATA.inventoryUnstructuredStats).map(x => {
    const inc = nasIds.has(lc(x.id)) || objects.some(o => /^UnstructuredData$/i.test(o.platformName || '') && lc(o.name).startsWith(lc(x.path || x.name).replace(/[\\/]+$/, '')));
    return [x.name || x.path || 'NAS share', x.totalSizeBytes != null ? fmtBytes(Number(x.totalSizeBytes)) : '—', x.filesCount != null ? Number(x.filesCount).toLocaleString('en-US') : '—', inc ? tone('Protected', 'good') : tone('No backup scope found', 'warn')];
  });

  // ── Malware ──
  const malBySev = {}, malByMachine = {};
  malware.forEach(e => {
    const sev = reportText(e.severity || e.state, 'Unknown');
    malBySev[sev] = (malBySev[sev] || 0) + 1;
    const m = e.machine?.displayName || e.objectName || e.name || 'Unknown';
    const t = e.detectionTimeUtc || e.detectionTime || e.creationTime;
    const r = malByMachine[m] || (malByMachine[m] = { n: 0, last: null, types: new Set(), sev: new Set() });
    r.n++; r.sev.add(sev); if (e.detectionType) r.types.add(reportText(e.detectionType, ''));
    if (t && (!r.last || new Date(t) > new Date(r.last))) r.last = t;
  });

  // ── Jobs ──
  const jobRows = jobs.map(j => {
    let gp = { app: '—', index: '—' }; try { gp = guestProcessingInfo(jobConfigRecord(j)); } catch (e) {}
    let q = { objects: 0, points: null }; try { q = jobProtectionSummary(j); } catch (e) {}
    let lr = reportText(j.lastResult, '—');
    if (/^(none|—)$/i.test(lr)) { const pj = perJobRows.find(e => lc(e.name) === lc(j.name)); if (pj && pj.lastResult && !/^(none|—|running)$/i.test(pj.lastResult)) lr = pj.lastResult; }
    const short = v => /enabled/i.test(v) ? tone('On', 'good') : /disabled/i.test(v) ? tone('Off', 'muted') : tone('—', 'muted');
    return { name: j.name || 'Job', type: jobTypeLabel(j.type || j.sessionType), platform: reportJobPlatform(j), lastResult: lr, lastRun: j.lastRun, objects: q.objects || j.objectsCount || 0, points: q.points, app: short(gp.app), index: short(gp.index), disabled: j.isDisabled === true || lc(j.status) === 'disabled' };
  }).sort((a, b) => ({ failed: 0, warning: 1 }[lc(a.lastResult)] ?? 2) - ({ failed: 0, warning: 1 }[lc(b.lastResult)] ?? 2) || a.name.localeCompare(b.name));
  const jobsFailed = jobRows.filter(j => lc(j.lastResult) === 'failed'), jobsWarn = jobRows.filter(j => lc(j.lastResult) === 'warning');

  // ── Restore point age (RPO) ──
  const rpRecentRaw = DATA.restorePointsRecent;
  const rpRecentOk = rpRecentRaw && !rpRecentRaw._error && L(rpRecentRaw).length > 0;
  const rpSource = rpRecentOk ? L(rpRecentRaw) : points;
  const latestById = {}, latestByName = {};
  rpSource.forEach(p => {
    const t = new Date(p.creationTime); if (isNaN(t)) return;
    if (p.backupObjectId && (!latestById[p.backupObjectId] || t > latestById[p.backupObjectId])) latestById[p.backupObjectId] = t;
    const n = lc(rpBaseName(p.name)); if (n && (!latestByName[n] || t > latestByName[n])) latestByName[n] = t;
  });
  const rpoSeen = new Set();
  const rpoRows = objects.filter(o => { const k = lc(o.name || o.id); if (!k || rpoSeen.has(k)) return false; rpoSeen.add(k); return true; }).map(o => {
    // Several objects can share a name (e.g. a VM backup and an agent backup of the same machine): use the newest point of any of them.
    const same = objects.filter(x => lc(x.name || x.id) === lc(o.name || o.id));
    let t = null, src = o;
    same.forEach(x => {
      let tx = latestById[x.id] || null;
      const alt = x.latestRestorePointTime || x.latestPointTime || x.lastRunTime;
      if (!tx && alt && !isNaN(new Date(alt))) tx = new Date(alt);
      if (tx && (!t || tx > t)) { t = tx; src = x; }
    });
    const tn = latestByName[lc(o.name)] || null;
    if (tn && (!t || tn > t)) { t = tn; const pn = rpSource.filter(p => lc(rpBaseName(p.name)) === lc(o.name)).sort((a, b) => new Date(b.creationTime) - new Date(a.creationTime))[0]; if (pn && pn.platformName) src = { platformName: pn.platformName }; }
    const hours = t ? (Date.now() - t) / 3600000 : null;
    const status = hours === null ? 'none' : hours <= 24 ? 'ok' : hours <= 168 ? 'warn' : 'bad';
    return { name: o.name || o.id, platform: reportHuman(src.platformName || o.platformName), latest: t, hours, status };
  }).sort((a, b) => ({ none: 0, bad: 1, warn: 2, ok: 3 }[a.status] - { none: 0, bad: 1, warn: 2, ok: 3 }[b.status]) || (b.hours || 0) - (a.hours || 0));
  const rpoOk = rpoRows.filter(r => r.status === 'ok'), rpoWarn = rpoRows.filter(r => r.status === 'warn'), rpoBad = rpoRows.filter(r => r.status === 'bad' || r.status === 'none');

  // ── Daily backup-session results (chart window = the period the data actually covers, max 30 days) ──
  const days = [];
  for (const d = new Date(chartStart); d <= today; d.setDate(d.getDate() + 1)) { const k = dayKey(d); const t = dayTotals[k] || {}; days.push({ key: k, date: new Date(d), ok: t.ok || 0, warn: t.warn || 0, fail: t.fail || 0 }); }

  // ── Agents (discovered computers in protection groups) ──
  const shortName = v => lc(v).split('.')[0];
  const protectedNames = new Set(objects.map(o => shortName(o.name)).filter(Boolean));
  const pgName = {}; agentGroups.forEach(g => { if (g.id) pgName[g.id] = g.name; });
  const agentRows = agentEntities.map(e => {
    const hasBackup = protectedNames.has(shortName(e.name));
    return { name: e.name || '—', group: pgName[e.protectionGroupId] || '—', os: reportHuman(e.operatingSystem), state: reportText(e.state, '—'), agent: reportHuman(e.agentStatus), reboot: e.rebootRequired === true, lastConnected: e.lastConnected, hasBackup };
  });
  const agentsNoBackup = agentRows.filter(a => !a.hasBackup && /^installed$/i.test(a.agent));
  const VMP = vmProtectionStatus();
  const vmUnprot = VMP.summary.flatMap(x => x.unprotected);
  const vmTotal = VMP.summary.reduce((a, x) => a + x.total, 0);
  const agentsNotInstalled = agentRows.filter(a => !/^installed$/i.test(a.agent));
  const agentsOffline = agentRows.filter(a => a.state !== '—' && !/online/i.test(a.state));
  const agentsReboot = agentRows.filter(a => a.reboot);

  // ── Roles ──
  const userRole = u => u.role || u.roleName || u.assignedRole || (Array.isArray(u.roles) ? u.roles.map(r => r.name).filter(Boolean).join(', ') : '');
  const admins = users.filter(u => /backup administrator/i.test(userRole(u)));
  const localAdminsGroup = admins.find(u => /(^|\\)administrators$/i.test(String(u.name || '')) || /builtin\\administrators/i.test(String(u.name || '')));

  // ── Mount servers ──
  const managedName = {}; managed.forEach(m => { if (m.id) managedName[m.id] = m.name; });
  const mountRows = mounts.map(m => ({ name: managedName[m.id] || m.name || m.hostName || m.id || '—', type: reportText(m.type), cache: m.settings?.writeCacheFolder || m.writeCacheFolder || '—', nfs: m.settings?.vPowerNFSPortSettings?.vPowerNFSPort ?? '—', mountPort: m.settings?.vPowerNFSPortSettings?.mountPort ?? '—', isDefault: m.isDefault === true }));
  const mountsOnC = mountRows.filter(m => /^c:\\/i.test(m.cache));

  // ── Checks & findings ──
  const checks = [];
  const FAIL_TITLE = { 'All enabled jobs scheduled': 'Enabled jobs without a schedule', 'Retention of at least 7 restore points / days': 'Short retention on backup jobs', 'Encryption on jobs writing to cloud / object storage': 'Unencrypted jobs writing to cloud / object storage', 'Storage-level health check enabled': 'Health check turned off on backup jobs', 'Periodic full backups configured': 'Jobs without periodic full backups', 'Application-aware processing on VM jobs': 'VM jobs without application-aware processing', 'Job durations stable (30 days)': 'Jobs running much longer than usual', 'Backups finish outside working hours': 'Backups running into working hours', 'Email notifications configured': 'Email notifications not configured', 'Jobs completing successfully': 'Jobs failing', 'Jobs without warnings': 'Jobs finishing with warnings', 'Backup session success rate ≥ 95%': 'Backup session success rate below 95%', 'No jobs failing repeatedly (30 days)': 'Jobs failing repeatedly (30 days)', 'No malware detection events': 'Malware detection events', 'MFA enabled for console access': 'MFA not enabled for console access', 'Immutable backup storage': 'No immutable backup storage', 'Configuration backup enabled': 'Configuration backup not enabled', 'Configuration backup encrypted': 'Configuration backup not encrypted', 'Recent configuration backup': 'Configuration backup out of date', 'Off-site / secondary copy (3-2-1)': 'No off-site / secondary copy (3-2-1)', 'Repository free space': 'Repositories running low on space', 'Network traffic encryption': 'Network traffic encryption not detected', 'Backup file encryption': 'Backup file encryption not detected', 'License validity': 'License expiring soon', 'Instance license headroom': 'Instance license nearly exhausted', 'Security & Compliance Analyzer': 'Security & Compliance Analyzer violations', 'Backup server certificate validity': 'Backup server certificate expiring', 'Discovered agent computers protected': 'Discovered agent computers without backups', 'Veeam Agent deployed on discovered computers': 'Veeam Agent missing on discovered computers', 'Agent computers online': 'Agent computers offline', 'Dedicated Backup Administrator group': 'Local Administrators group has Backup Administrator rights', 'Limited Backup Administrator accounts': 'Many Backup Administrator accounts', 'vPower NFS write cache off the system drive': 'vPower NFS write cache on the system drive', 'Restore points within 7 days': 'Objects without a restore point in the last 7 days', 'Restore points within 24 hours': 'Objects with restore points older than 24 hours', 'Restore testing (SureBackup)': 'No restore testing (SureBackup) configured', 'All virtual machines protected': 'Virtual machines without protection' };
  const chk = (ok, sev, area, title, detail, rec) => checks.push({ ok, sev, area, title: ok ? title : (FAIL_TITLE[title] || title), detail, rec });
  const names = (arr, n = 3) => arr.slice(0, n).map(x => x.name).join(', ') + (arr.length > n ? ` +${arr.length - n} more` : '');
  if (jobRows.length) chk(!jobsFailed.length, 'High', 'Jobs', 'Jobs completing successfully', jobsFailed.length ? `${jobsFailed.length} job(s) last finished with Failed: ${names(jobsFailed)}` : 'No job has a Failed last result', 'Investigate the failed jobs, resolve the root cause and run them again so a recent restore point exists.');
  {
    // Session history can reveal failing jobs the job list does not (deleted or disabled jobs, or a
    // retry that succeeded after many failures).
    const listed = new Set(jobRows.map(j => lc(j.name)));
    const alreadyFailed = new Set(jobsFailed.map(j => lc(j.name)));
    const failingAll = perJobRows.filter(e => !alreadyFailed.has(lc(e.name)) && (lc(e.lastResult) === 'failed' || (e.total >= 3 && e.fail / e.total >= 0.5)));
    // A job that is gone from the job list and has not run for 2+ days was most likely deleted: report it separately, at low priority.
    const goneOld = e => !!e.deleted;
    const failing = failingAll.filter(e => !goneOld(e)), deletedFailing = failingAll.filter(goneOld);
    const cause = e => { const g = problemGroups.find(x => lc(x.jobName || x.name) === lc(e.name) && /failed/i.test(x.result) && x.msg); if (!g) return ''; const m = g.msg.replace(/\s+/g, ' ').trim(); return ` — cause: ${m.length > 120 ? m.slice(0, 117) + '…' : m}`; };
    const desc = e => `${e.name} (${e.fail} of ${e.total} runs failed${lc(e.lastResult) === 'failed' ? ', last run failed' : ''}${listed.size && !listed.has(lc(e.name)) && !/endpoint/i.test(String(e.type || '')) ? '; not in the current job list but still running' : ''})${cause(e)}`;
    if (perJobRows.length) chk(!failing.length, 'High', 'Sessions', 'No jobs failing repeatedly (30 days)',
      failing.length ? `${failing.length} job(s): ${failing.slice(0, 3).map(desc).join('; ')}${failing.length > 3 ? ` +${failing.length - 3} more` : ''}` : 'No job failed in most of its runs or on its last run',
      'Fix the cause shown in the session messages (see Backup Session History). Remove jobs that are no longer needed so they stop failing.');
    if (deletedFailing.length) chk(false, 'Low', 'Sessions', 'Deleted jobs had failures', `${deletedFailing.length} job(s) no longer in the job list failed before they were removed: ${deletedFailing.slice(0, 3).map(e => `${e.name} (${e.fail} of ${e.total} failed, last run ${reportDate(e.last)})`).join('; ')}${deletedFailing.length > 3 ? ` +${deletedFailing.length - 3} more` : ''}`, 'Confirm these jobs were removed on purpose and that the workloads they protected are covered by another job. Their old backups may still use repository space.');
  }
  if (jobRows.length) chk(!jobsWarn.length, 'Medium', 'Jobs', 'Jobs without warnings', jobsWarn.length ? `${jobsWarn.length} job(s) last finished with Warning: ${names(jobsWarn)}` : 'No job has a Warning last result', 'Review the session logs for these jobs; warnings often hide skipped objects or failed guest processing.');
  if (sDone) chk(successRate >= 95, successRate < 85 ? 'High' : 'Medium', 'Sessions', 'Backup session success rate ≥ 95%', `${successRate}% of ${sDone.toLocaleString('en-US')} completed backup sessions succeeded (${sWarn} warning, ${sFail} failed)`, 'Work through the recurring warnings and failures shown in the Backup Session History section.');
  let malRecentN = 0;
  {
    const malTime = e => { const t = e.detectionTimeUtc || e.detectionTime || e.creationTime; const d = t ? new Date(t) : null; return d && !isNaN(d) ? d : null; };
    const malCut = Date.now() - 14 * 86400000;
    const malRecent = malware.filter(e => { const d = malTime(e); return !d || d.getTime() >= malCut; });
    malRecentN = malRecent.length;
    const malMachines = list => new Set(list.map(e => e.machine?.displayName || e.objectName || e.name || 'Unknown')).size;
    const malLatest = malware.map(malTime).filter(Boolean).sort((a, b) => b - a)[0] || null;
    const malLatestTxt = malLatest ? fmtDate(malLatest.toISOString()) : 'unknown';
    const malRec = 'Triage each event, scan affected restore points and mark them clean or infected before using them for recovery.';
    if (!malware.length) chk(true, 'High', 'Malware', 'No malware detection events', 'No events reported', malRec);
    else if (malRecent.length) chk(false, 'High', 'Malware', 'No malware detection events', `${malRecent.length} event(s) on ${malMachines(malRecent)} machine(s) in the last 14 days (latest ${malLatestTxt})${malware.length > malRecent.length ? `; ${malware.length - malRecent.length} older event(s)` : ''}`, malRec);
    else chk(false, 'Medium', 'Malware', 'Older malware detection events', `${malware.length} event(s) on ${malMachines(malware)} machine(s), none in the last 14 days (latest ${malLatestTxt})`, 'Review the older events and mark the affected restore points clean or infected, so they are not used for recovery by mistake.');
  }
  chk(mfa === true, 'High', 'Security', 'MFA enabled for console access', mfa === true ? 'Global MFA is enabled' : mfa === false ? 'Global MFA is disabled' : 'MFA status was not returned by the API', 'Enable multi-factor authentication for all Backup & Replication console users.');
  if (repoRows.length) chk(immutableAny, 'High', 'Security', 'Immutable backup storage', immutableAny ? `${repoRows.filter(r => r.immutable).length} repository(ies) with immutability` : 'No repository reports immutability', 'Add a hardened Linux repository or object storage with object lock, and target at least one copy there.');
  chk(cfgEnabled === true, 'High', 'Resilience', 'Configuration backup enabled', cfgEnabled === true ? 'Configuration backup is enabled' : cfgEnabled === false ? 'Configuration backup is disabled' : 'Configuration backup status not returned', 'Enable the configuration backup job and store it on a repository other than the backup server.');
  if (cfgEnabled) chk(cfgEnc, 'Medium', 'Resilience', 'Configuration backup encrypted', cfgEnc ? 'Encryption is enabled' : 'Encryption is not enabled', 'Enable encryption on the configuration backup so stored credentials are included and protected.');
  if (cfgEnabled) chk(cfgAgeDays !== null && cfgAgeDays <= 7, 'Medium', 'Resilience', 'Recent configuration backup', cfgAgeDays === null ? 'No successful configuration backup time returned' : `Last successful backup ${cfgAgeDays} day(s) ago`, 'Schedule the configuration backup at least daily and confirm it completes.');
  if (repoRows.length) chk(offsiteRepo || copyJobs > 0, 'Medium', 'Resilience', 'Off-site / secondary copy (3-2-1)', offsiteRepo || copyJobs ? `${copyJobs} backup copy job(s); ${offsiteRepo ? 'object/cloud storage present' : 'no object/cloud storage'}` : 'No backup copy jobs or object/cloud repositories found', 'Add a backup copy job or capacity tier to keep a second copy off-site.');
  const fullRepos = repoRows.filter(r => r.used !== null && r.used >= 85), nearRepos = repoRows.filter(r => r.used !== null && r.used >= 75 && r.used < 85);
  if (repoRows.some(r => r.used !== null)) chk(!fullRepos.length && !nearRepos.length, fullRepos.length ? 'High' : 'Medium', 'Capacity', 'Repository free space', fullRepos.length || nearRepos.length ? [fullRepos.length ? `${fullRepos.length} ≥85% used (${names(fullRepos)})` : '', nearRepos.length ? `${nearRepos.length} 75–85% used (${names(nearRepos)})` : ''].filter(Boolean).join('; ') : 'All repositories below 75% used', 'Extend the affected repositories, adjust retention or move backups to another extent.');
  chk(trafficEnc, 'Low', 'Security', 'Network traffic encryption', trafficEnc ? 'Encryption rule detected' : 'No traffic encryption rule detected', 'Enable traffic encryption for data crossing untrusted networks.');
  if (objects.length || backups.length || je.known) chk(backupEnc, 'Medium', 'Security', 'Backup file encryption', je.known ? `${encText} use backup file encryption` : (backupEnc ? 'Encrypted backups detected' : 'No encrypted backups detected'), 'Enable storage-level encryption on jobs that write to removable, off-site or cloud targets.');
  if (daysLeft !== null) chk(daysLeft >= 90, daysLeft < 30 ? 'High' : 'Medium', 'License', 'License validity', `License expires in ${daysLeft} day(s)${exp ? ' (' + reportDate(exp) + ')' : ''}`, 'Plan the license renewal before expiry to avoid job interruption.');
  if (instPct !== null) chk(instPct < 90, 'Medium', 'License', 'Instance license headroom', `${instUsed} of ${instLic} instances used (${instPct}%)`, 'Add instances or release unused ones before reaching the limit.');
  if (bp.length) chk(!bpFail.length, 'Medium', 'Security', 'Security & Compliance Analyzer', `${bpPass.length} OK, ${bpFail.length} violation(s)${bpWarn.length ? `, ${bpWarn.length} warning` : ''}${bpUnk.length ? `, ${bpUnk.length} unable to check` : ''}${bpFail.length ? ' — e.g. ' + bpFail.slice(0, 2).map(b => b.bestPractice).filter(Boolean).join('; ') : ''}`, 'Remediate the Security & Compliance Analyzer violations listed in the Security section, or document an accepted exception for each.');
  if (certDays !== null) chk(certDays >= 90, certDays < 30 ? 'High' : 'Medium', 'Security', 'Backup server certificate validity', `Certificate ${cert.subject || ''} expires in ${certDays} day(s) (${reportDate(certExp)})`.replace('  ', ' '), 'Renew or replace the backup server certificate before it expires; expired certificates break console, agent and component connections.');
  if (VMP.available && vmTotal) chk(!vmUnprot.length, 'Medium', 'Workloads', 'All virtual machines protected',
    vmUnprot.length ? `${vmUnprot.length} of ${vmTotal} VMs have no backup, replica or agent backup — ${vmUnprot.filter(v => !v.off).length} of them are running (${VMP.summary.map(x => `${x.label.replace(/ VMs$/, '')}: ${x.unprotected.length} of ${x.total}`).join(', ')})` : `All ${vmTotal} VMs in the inventory are protected`,
    'Confirm with the owners whether these VMs need protection; add them to a backup job, or document them as out of scope (test or disposable VMs).');
  if (agentRows.length) {
    chk(!agentsNoBackup.length, 'Medium', 'Agents', 'Discovered agent computers protected', agentsNoBackup.length ? `${agentsNoBackup.length} of ${agentRows.length} computers with an agent have no backup` : `All ${agentRows.length} discovered computers have backups`, 'Add these computers to an agent backup job or policy, or remove them from the protection group if they are out of scope.');
    chk(!agentsNotInstalled.length, 'Medium', 'Agents', 'Veeam Agent deployed on discovered computers', agentsNotInstalled.length ? `${agentsNotInstalled.length} computer(s) without an installed agent` : 'Agent installed on all discovered computers', 'Check the protection group rescan results and deploy or upgrade Veeam Agent on these computers.');
    chk(!agentsOffline.length, 'Low', 'Agents', 'Agent computers online', agentsOffline.length ? `${agentsOffline.length} computer(s) not online: ${names(agentsOffline)}` : 'All discovered computers online', 'Verify these computers are still in service and reachable from the backup server.');
  }
  if (admins.length) {
    chk(!localAdminsGroup, 'Medium', 'Security', 'Dedicated Backup Administrator group', localAdminsGroup ? `${localAdminsGroup.name} holds the Backup Administrator role` : 'Backup Administrator role is not assigned to the local Administrators group', 'Assign the Backup Administrator role to a dedicated group or named accounts and remove the local Administrators group, as recommended in the Veeam security best practices.');
    chk(admins.length <= 3, 'Low', 'Security', 'Limited Backup Administrator accounts', `${admins.length} user(s) or group(s) hold the Backup Administrator role`, 'Apply least privilege: keep Backup Administrator to a small group and use Backup Operator / Restore Operator / Viewer roles for others.');
  }
  if (mountRows.length) chk(!mountsOnC.length, 'Low', 'Infrastructure', 'vPower NFS write cache off the system drive', mountsOnC.length ? `${mountsOnC.length} mount server(s) keep the write cache on C:\\` : 'Write cache folders are on non-system volumes', 'Move the vPower NFS write cache to a non-system volume with enough free space for Instant Recovery and SureBackup.');
  if (rpoRows.length) {
    chk(!rpoBad.length, 'High', 'Recoverability', 'Restore points within 7 days', rpoBad.length ? `${rpoBad.length} of ${rpoRows.length} protected objects have no restore point in the last 7 days: ${names(rpoBad)}` : `All ${rpoRows.length} protected objects have a restore point within 7 days`, 'Check why these objects are no longer backed up (failed, disabled or removed jobs) and restore protection, or retire them from scope.');
    chk(!rpoWarn.length, 'Medium', 'Recoverability', 'Restore points within 24 hours', rpoWarn.length ? `${rpoWarn.length} object(s) have a latest restore point 1–7 days old: ${names(rpoWarn)}` : 'All recently protected objects have a restore point within 24 hours', 'Confirm these objects meet the agreed RPO; if daily recovery is required, schedule their jobs at least daily.');
  }
  if (jobRows.length) { const sure = jobRows.filter(j => /surebackup/i.test(j.type)).length; chk(sure > 0, 'Medium', 'Recoverability', 'Restore testing (SureBackup)', sure ? `${sure} SureBackup job(s) configured` : 'No SureBackup jobs found', 'Configure SureBackup jobs to verify recoverability of critical workloads automatically.'); }
  // ── Job settings best practices (read from each job's configuration) ──
  const OFFSITE_RE = /s3|azure|amazon|google|wasabi|ibm|cloud|vault|objectstorage/i;
  const repoKind = {}; [...repos, ...sobr].forEach(r => { if (r && r.id) repoKind[lc(r.id)] = { name: r.name || '', offsite: OFFSITE_RE.test(String(r.type || '')) }; });
  const jobCfgRows = jobs.map(j => { let c = {}; try { c = jobConfigRecord(j) || {}; } catch (e) {} return { name: j.name || c.name || 'Job', type: String(c.type || j.type || ''), c, disabled: j.isDisabled === true || c.isDisabled === true || lc(j.status) === 'disabled' }; })
    .filter(x => !x.disabled && x.c.storage && /backup/i.test(x.type) && !/copy|surebackup/i.test(x.type));
  const jb = { healthOff: [], noFull: [], shortRet: [], appOff: [], encOff: [], unsched: [] };
  jobCfgRows.forEach(x => {
    const st = x.c.storage || {}, adv = st.advancedSettings || {}, rp = st.retentionPolicy || {}, sch = x.c.schedule;
    x.health = adv.backupHealth?.isEnabled; x.synth = adv.syntheticFulls?.isEnabled; x.active = adv.activeFulls?.isEnabled;
    x.enc = adv.storageData?.encryption?.isEnabled; x.gfs = st.gfsPolicy?.isEnabled === true;
    x.retQ = Number(rp.quantity); x.retT = rp.type ? (/point/i.test(rp.type) ? 'restore points' : 'days') : '';
    const repo = repoKind[lc(st.backupRepositoryId)]; x.offsite = !!repo?.offsite; x.repo = repo?.name || '';
    x.app = /VSphereBackup|HyperVBackup/i.test(x.type) ? x.c.guestProcessing?.appAwareProcessing?.isEnabled : undefined;
    x.scheduled = sch ? (sch.runAutomatically === true || ['daily', 'monthly', 'periodically', 'continuously', 'afterThisJob'].some(k => sch[k]?.isEnabled === true)) : undefined;
    if (x.health === false) jb.healthOff.push(x);
    if (x.synth === false && x.active === false) jb.noFull.push(x);
    if (Number.isFinite(x.retQ) && x.retQ > 0 && x.retQ < 7 && !x.gfs) jb.shortRet.push(x);
    if (x.app === false) jb.appOff.push(x);
    if (x.offsite && x.enc === false) jb.encOff.push(x);
    if (x.scheduled === false) jb.unsched.push(x);
  });
  if (jobCfgRows.length) {
    const nn = (arr, n = 4) => names(arr, n);
    chk(!jb.unsched.length, 'Medium', 'Jobs', 'All enabled jobs scheduled', jb.unsched.length ? `${jb.unsched.length} enabled job(s) only run manually: ${nn(jb.unsched)}` : 'Every enabled backup job has a schedule', 'Schedule these jobs to run automatically, or disable them if they are no longer needed. Manual-only jobs are easily forgotten.');
    chk(!jb.shortRet.length, 'Medium', 'Jobs', 'Retention of at least 7 restore points / days', jb.shortRet.length ? `${jb.shortRet.length} job(s) keep fewer than 7 restore points or days without GFS: ${jb.shortRet.slice(0, 4).map(x => `${x.name} (${x.retQ} ${x.retT})`).join(', ')}${jb.shortRet.length > 4 ? ` +${jb.shortRet.length - 4} more` : ''}` : 'All backup jobs keep at least 7 restore points or days, or use GFS', 'Increase retention to at least 7 days (14+ recommended) or enable GFS, so a ransomware or corruption event found late can still be recovered from.');
    chk(!jb.encOff.length, 'Medium', 'Security', 'Encryption on jobs writing to cloud / object storage', jb.encOff.length ? `${jb.encOff.length} job(s) write unencrypted to object or cloud storage: ${nn(jb.encOff)}` : (jobCfgRows.some(x => x.offsite) ? 'All jobs that target object or cloud storage are encrypted' : 'No backup job writes directly to object or cloud storage'), 'Enable backup file encryption in the job storage settings (Advanced → Storage) for every job that leaves the site.');
    chk(!jb.healthOff.length, 'Low', 'Jobs', 'Storage-level health check enabled', jb.healthOff.length ? `${jb.healthOff.length} of ${jobCfgRows.length} backup job(s) have the health check turned off: ${nn(jb.healthOff)}` : 'All backup jobs run a periodic health check', 'Enable "Storage-level corruption guard" (health check) in the job advanced settings, for example monthly, so silent corruption in the backup chain is detected and repaired.');
    chk(!jb.noFull.length, 'Low', 'Jobs', 'Periodic full backups configured', jb.noFull.length ? `${jb.noFull.length} job(s) have neither synthetic nor active full backups (forever incremental): ${nn(jb.noFull)}` : 'All backup jobs create periodic full backups', 'Forever-incremental chains are supported, but combine them with a health check, or schedule a weekly synthetic full to keep chains short.');
    if (jobCfgRows.some(x => x.app !== undefined)) chk(!jb.appOff.length, 'Low', 'Jobs', 'Application-aware processing on VM jobs', jb.appOff.length ? `${jb.appOff.length} VM backup job(s) without application-aware processing: ${nn(jb.appOff)}` : 'All VM backup jobs use application-aware processing', 'Enable application-aware processing for jobs that protect SQL Server, Exchange, Active Directory, Oracle or SharePoint VMs, so backups are transactionally consistent and logs are truncated.');
  }
  // ── Backup window: last run much longer than the 30-day average, or running into working hours ──
  const fmtDur = sec => { if (sec === null || sec === undefined || !isFinite(sec)) return '—'; sec = Math.round(sec); const h = Math.floor(sec / 3600), m = Math.floor(sec % 3600 / 60); return h ? `${h} h ${m} min` : m ? `${m} min` : `${sec} s`; };
  const durRows = perJobRows.filter(e => !e.deleted && e.runs >= 3 && e.avgDur > 0 && e.lastDur > 0);
  const slowJobs = durRows.filter(e => e.lastDur >= e.avgDur * 1.5 && e.lastDur - e.avgDur >= 900);
  const intoWork = durRows.filter(e => { if (!e.last || isNaN(e.last)) return false; const st = new Date(e.last), en = new Date(st.getTime() + e.lastDur * 1000), wd = en.getDay(); const outside = st.getHours() < 8 || st.getHours() >= 18 || st.getDay() !== en.getDay(); return wd >= 1 && wd <= 5 && en.getHours() >= 8 && en.getHours() < 18 && outside; });
  if (durRows.length) {
    chk(!slowJobs.length, 'Low', 'Sessions', 'Job durations stable (30 days)', slowJobs.length ? `${slowJobs.length} job(s) took much longer than usual on their last run: ${slowJobs.slice(0, 3).map(e => `${e.name} (${fmtDur(e.lastDur)} vs ${fmtDur(e.avgDur)} average)`).join('; ')}${slowJobs.length > 3 ? ` +${slowJobs.length - 3} more` : ''}` : 'No job ran much longer than its 30-day average on its last run', 'Check for growing data, a slow repository or network, or a full backup landing on the same night as other jobs. Long runs can overlap the next schedule.');
    chk(!intoWork.length, 'Low', 'Sessions', 'Backups finish outside working hours', intoWork.length ? `${intoWork.length} job(s) started outside working hours but ran past 08:00 on a weekday: ${names(intoWork)}` : 'No overnight job ran into working hours (08:00–18:00) on its last run', 'Start these jobs earlier, split large jobs, or add proxy/repository capacity so backups finish before users start work.');
  }
  // ── Email notifications ──
  {
    const em = DATA.emailSettings && !DATA.emailSettings._error ? DATA.emailSettings : null;
    const go = DATA.generalOptions && !DATA.generalOptions._error ? DATA.generalOptions : null;
    const smtp = em?.smtpServerName || go?.emailSettings?.smtpServerName || '';
    const on = em?.notificationsEnabled ?? go?.notificationEnabled ?? null;
    const es = em?.emailSettings || go?.emailSettings || {};
    if (em || go) {
      const ok = on === true && !!smtp && !!es.to && es.notifyOnFailure !== false;
      chk(ok, 'Medium', 'Monitoring', 'Email notifications configured', ok ? `Email notifications are on (SMTP server set; failure${es.notifyOnWarning !== false ? ' and warning' : ''} alerts enabled)` : on !== true ? 'Global email notifications are turned off' : !smtp ? 'No SMTP server is configured' : !es.to ? 'No recipient address is configured' : 'Alerts on failure are turned off', 'Configure email notifications (Main menu → General Options → E-mail Settings) with failure and warning alerts, so failed jobs are noticed the same day.');
    }
  }
  // ── VBR 13 high availability (shown only as a plus when configured) ──
  {
    const I = haClusterInfo(DATA.haCluster);
    if (I.state === 'cluster') checks.push({ ok: I.ok, sev: 'Medium', area: 'Resilience', title: I.ok ? 'High availability cluster (VBR 13)' : 'High availability cluster ' + I.health.toLowerCase(), detail: `Backup server runs as a two-node HA cluster${I.h.clusterDnsName ? ' (' + I.h.clusterDnsName + ')' : ''}: ${I.health.toLowerCase()}${I.nodes.length ? ' — ' + I.nodes.map(n => (n.name || 'node') + ' ' + (n.state || '')).join(', ') : ''}`, rec: 'Check both cluster nodes and their database synchronisation in the VBR console.' });
  }
  const sevRank = { High: 0, Medium: 1, Low: 2 };
  const findings = checks.filter(c => !c.ok).sort((a, b) => sevRank[a.sev] - sevRank[b.sev]);
  const passed = checks.filter(c => c.ok);
  const sevCount = s => findings.filter(f => f.sev === s).length;
  // Health score = share of passed checks, weighted by severity (High 3, Medium 2, Low 1).
  // Any open High finding caps the score at 74, so it can never show as healthy.
  const W = { High: 3, Medium: 2, Low: 1 };
  const wAll = checks.reduce((n, c) => n + (W[c.sev] || 1), 0), wOk = checks.filter(c => c.ok).reduce((n, c) => n + (W[c.sev] || 1), 0);
  let healthScore = wAll ? Math.round(wOk / wAll * 100) : 100;
  if (sevCount('High')) healthScore = Math.min(healthScore, 74);
  const scoreTone = healthScore >= 80 ? 'good' : healthScore >= 60 ? 'warn' : 'bad';
  const biggestRisk = findings.length ? { title: findings[0].title, detail: findings[0].detail, sev: findings[0].sev, rec: findings[0].rec } : null;
  const overall = sevCount('High') ? { label: 'Action required', tone: 'bad' } : sevCount('Medium') ? { label: 'Needs attention', tone: 'warn' } : { label: 'Healthy', tone: 'good' };

  // ── Sections ──
  const yesNo = (v, goodWhenTrue = true) => v === null || v === undefined ? tone('Not reported', 'muted') : tone(v ? 'Yes' : 'No', (v === goodWhenTrue) ? 'good' : 'bad');
  const haLines = [];
  if (lc(si.platform) === 'linux') {
    const I = haClusterInfo(DATA.haCluster);
    if (I.state === 'none') haLines.push(['High availability', 'Not configured']);
    else if (I.state === 'error') haLines.push(['High availability', 'Status unavailable']);
    else { haLines.push(['High availability', tone('Cluster · ' + I.health, I.ok ? 'good' : 'warn')]); if (I.h.clusterDnsName) haLines.push(['Cluster DNS', I.h.clusterDnsName]); I.nodes.forEach(n => haLines.push([n.role === 'Leader' ? 'Primary node' : 'Secondary node', `${n.name || n.fqdn || '—'} · ${n.state || '—'}`])); }
  }
  const sections = [];
  sections.push({ id: 'server', title: 'Backup Server & License', tiles: [
      { label: 'VBR version', value: si.buildVersion || si.buildNumber || '—' },
      { label: 'Edition', value: reportText(lic.edition) },
      { label: 'License status', value: reportText(lic.status || lic.licenseStatus), tone: /valid/i.test(lic.status || '') ? 'good' : undefined },
      { label: 'License expires in', value: daysLeft === null ? '—' : daysLeft + ' days', tone: daysLeft === null ? undefined : daysLeft < 30 ? 'bad' : daysLeft < 90 ? 'warn' : 'good' },
      { label: 'Certificate expires in', value: certDays === null ? '—' : certDays + ' days', tone: certDays === null ? undefined : certDays < 30 ? 'bad' : certDays < 90 ? 'warn' : 'good' }
    ], blocks: [
      { type: 'kv', title: 'Backup server', rows: [['Server name', server], ['Version', si.buildVersion || si.buildNumber || '—'], ['Operating system', si.platform || si.osType || '—'], ['Database', reportText(si.databaseVendor)], ['Database server', si.sqlServerName || si.databaseServerName || 'Local / not reported'], ...haLines, ['Certificate subject', cert ? (cert.subject || cert.issuedTo || '—') : tone('Not reported', 'muted')], ['Certificate valid until', certExp ? tone(reportDate(certExp) + (certDays !== null ? ` (${certDays} days)` : ''), certDays === null ? 'muted' : certDays < 30 ? 'bad' : certDays < 90 ? 'warn' : 'good') : '—'], ['Certificate issuer', cert ? `${cert.issuedBy || '—'}${cert.isTrusted === false ? ' (self-signed / not trusted)' : ''}` : '—']] },
      { type: 'kv', title: 'Configuration backup & license', rows: [['Configuration backup', cfgEnabled === null ? tone('Not reported', 'muted') : tone(cfgEnabled ? 'Enabled' : 'Disabled', cfgEnabled ? 'good' : 'bad')], ['Encryption', yesNo(cfgEnabled ? cfgEnc : null)], ['Last successful run', fdt(cfgLast)], ['Licensed to', reportText(lic.licensedTo || lic.company)], ['Instances used', isNaN(instUsed) ? '—' : `${instUsed} of ${isNaN(instLic) ? '—' : instLic}${instPct !== null ? ` (${instPct}%)` : ''}`], ['Expiration date', exp ? reportDate(exp) : '—']] }
    ] });
  const secBlocks = [
    { type: 'table', title: 'Users, groups & roles (counts only, names are not shown)', columns: [{ h: 'Role', w: 3.5 }, { h: 'Type', w: 2.2 }, { h: 'Accounts', w: 1.3, a: 'r' }, { h: 'MFA on', w: 1.5, a: 'r' }],
      rows: Object.values(users.reduce((g, u) => { const k = (userRole(u) || 'Not assigned') + '|' + reportHuman(u.type); const e = g[k] = g[k] || { role: userRole(u) || 'Not assigned', type: reportHuman(u.type), n: 0, mfa: 0, known: 0 }; e.n++; if (u.mfaEnabled === true || u.mfaEnabled === false) { e.known++; if (u.mfaEnabled) e.mfa++; } return g; }, {})).map(e => [e.role, e.type, e.n, e.known ? tone(`${e.mfa} of ${e.n}`, e.mfa < e.n ? 'bad' : 'good') : tone('—', 'muted')]),
      empty: 'No user or group records returned' }
  ];
  if (bp.length) secBlocks.push({ type: 'table', deckLimit: 8, title: 'Security & Compliance Analyzer — items needing action', columns: [{ h: 'Status', w: 1.2 }, { h: 'Best practice', w: 5 }, { h: 'Note', w: 3 }],
    rows: [...bpFail, ...bpWarn, ...bpUnk].map(b => [tone(reportHuman(reportText(b.status, '—')), bpFail.includes(b) ? 'bad' : 'warn'), b.bestPractice || '—', b.note || '—']), empty: bp.length ? 'All analyzer checks passed' : 'The analyzer returned no results' });
  if (exclusions.length) secBlocks.push({ type: 'table', deck: false, title: 'Global VM exclusions', columns: [{ h: 'Object', w: 3 }, { h: 'Platform', w: 2 }, { h: 'Note', w: 4 }], rows: exclusions.map(x => { const o = x.inventoryObject || {}; return [o.name || x.name || '—', reportText(o.platform), x.note || '—']; }) });
  sections.push({ id: 'security', title: 'Security & Compliance', tiles: [
      { label: 'Console MFA', value: mfa === null ? 'Unknown' : mfa ? 'Enabled' : 'Disabled', tone: mfa ? 'good' : mfa === false ? 'bad' : undefined },
      { label: 'Immutability', value: immutableAny ? 'Present' : 'Not found', tone: immutableAny ? 'good' : 'bad' },
      { label: 'Config backup encryption', value: cfgEnc ? 'Enabled' : 'Off', tone: cfgEnc ? 'good' : 'warn' },
      { label: 'Traffic encryption', value: trafficEnc ? 'Enabled' : 'Not detected', tone: trafficEnc ? 'good' : 'warn' },
      { label: 'Backup encryption', value: encText, tone: je.known ? (je.enc === je.known && je.enc > 0 ? 'good' : 'warn') : (backupEnc ? 'good' : 'warn') },
      { label: 'Backup administrators', value: String(admins.length), tone: localAdminsGroup ? 'warn' : undefined }
    ], blocks: secBlocks });
  const infraBlocks = [
    { type: 'table', title: 'Backup repositories', columns: [{ h: 'Name', w: 3 }, { h: 'Type', w: 2.4 }, { h: 'Host / gateway', w: 2.4 }, { h: 'Capacity', w: 1.3, a: 'r' }, { h: 'Free', w: 1.3, a: 'r' }, { h: 'Used', w: 1, a: 'r' }, { h: 'Immutable', w: 1.2, a: 'c' }],
      rows: repoRows.map(r => [r.name, r.type, r.host, r.objStore ? 'No fixed size' : fbytes(r.cap), r.objStore ? '—' : fbytes(r.free), r.used === null ? '—' : tone(r.used + '%', r.used >= 85 ? 'bad' : r.used >= 75 ? 'warn' : 'good'), r.immutable ? tone('Yes', 'good') : tone('No', 'muted')]), empty: 'No repositories returned' }
  ];
  if (sobr.length) infraBlocks.push({ type: 'table', title: 'Scale-out backup repositories', columns: [{ h: 'Name', w: 2.5 }, { h: 'Placement', w: 2 }, { h: 'Performance extents', w: 4 }, { h: 'Capacity tier', w: 1.5 }, { h: 'Archive tier', w: 1.5 }],
    rows: sobr.map(r => { const d = sobrDetails.find(x => x.id === r.id) || r; const ext = d.extents || d.performanceTier?.extents || []; const pol = d.policyType || d.placementPolicy || d.policy; return [r.name || 'SOBR', reportText(pol, 'Not reported'), Array.isArray(ext) ? ext.map(e => e.repository?.name || e.name || e.repositoryName || '').filter(Boolean).join(', ') || '—' : '—', d.capacityTier?.isEnabled === true ? tone('Enabled', 'good') : d.capacityTier?.isEnabled === false ? tone('Disabled', 'muted') : '—', d.archiveTier?.isEnabled === true ? tone('Enabled', 'good') : d.archiveTier?.isEnabled === false ? tone('Disabled', 'muted') : '—']; }) });
  infraBlocks.push({ type: 'table', title: 'Backup proxies', columns: [{ h: 'Name', w: 3 }, { h: 'Type', w: 2.5 }, { h: 'Host', w: 3 }, { h: 'Max tasks', w: 1.2, a: 'r' }, { h: 'Transport', w: 1.6 }],
    rows: proxies.map(p => { const s = p.server || {}; return [p.name || 'Proxy', reportHuman(p.type), s.hostName || p.hostName || '—', s.maxTaskCount ?? p.maxTaskCount ?? '—', reportHuman(reportText(s.transportMode || p.transportMode, 'Auto'))]; }), empty: 'No proxies returned' });
  if (mountRows.length) infraBlocks.push({ type: 'table', deck: false, title: 'Mount servers', columns: [{ h: 'Server', w: 3 }, { h: 'Type', w: 1.4 }, { h: 'vPower NFS write cache', w: 4 }, { h: 'NFS port', w: 1.2, a: 'r' }, { h: 'Mount port', w: 1.3, a: 'r' }, { h: 'Default', w: 1.1, a: 'c' }],
    rows: mountRows.map(m => [m.name, m.type, /^c:\\/i.test(m.cache) ? tone(m.cache, 'warn') : m.cache, m.nfs, m.mountPort, m.isDefault ? 'Yes' : 'No']) });
  infraBlocks.push({ type: 'table', deck: false, title: 'Managed servers', columns: [{ h: 'Name', w: 4 }, { h: 'Type', w: 3 }, { h: 'Platform', w: 3 }], rows: managed.map(m => [m.name || '—', reportHuman(m.type), reportHuman(m.viHostType || m.osType || m.platform)]), empty: 'No managed servers returned' });
  if (wan.length) infraBlocks.push({ type: 'table', title: 'WAN accelerators', columns: [{ h: 'Name', w: 3 }, { h: 'Server', w: 3 }, { h: 'Port', w: 1, a: 'r' }, { h: 'Cache', w: 3 }, { h: 'High bandwidth', w: 1.6 }],
    rows: wan.map(w => { const sv = w.server || {}, c = w.cache || {}; const host = managed.find(m => m.id === sv.hostId); return [w.name || '—', host ? (host.name || host.hostName) : '—', sv.trafficPort ?? '—', (c.cacheFolder || '—') + (c.cacheSize ? ` (${c.cacheSize} ${c.cacheSizeUnit || 'GB'})` : ''), sv.highBandwidthModeEnabled === true ? 'Enabled' : sv.highBandwidthModeEnabled === false ? 'Disabled' : '—']; }) });
  sections.push({ id: 'infrastructure', title: 'Infrastructure & Capacity', tiles: [
      { label: 'Repositories', value: String(repoRows.length) },
      { label: 'Total capacity', value: fbytes(capTotal) },
      { label: 'Free space', value: fbytes(freeTotal) },
      { label: 'Capacity used', value: capUsedPct === null ? '—' : capUsedPct + '%', tone: capUsedPct === null ? undefined : capUsedPct >= 85 ? 'bad' : capUsedPct >= 75 ? 'warn' : 'good' },
      ...(objRepoCount ? [{ label: 'Object / cloud repos', value: String(objRepoCount), sub: 'not in capacity totals' }] : []),
      { label: 'Proxies', value: String(proxies.length) },
      { label: 'Managed servers', value: String(managed.length) }
    ], blocks: infraBlocks });
  const wlBlocks = [];
  const nasHasFiles = L(DATA.inventoryUnstructuredStats).some(x => x.filesCount != null);
  const nasProt = nasRows.filter(r => r[3] && r[3].tone === 'good');
  if (nasProt.length) wlBlocks.push({ type: 'table', deck: false, title: `Protected file shares (${nasProt.length} of ${nasRows.length})`,
    columns: nasHasFiles ? [{ h: 'Share', w: 5 }, { h: 'Size', w: 2.5 }, { h: 'Files', w: 2, a: 'r' }] : [{ h: 'Share', w: 6 }, { h: 'Size (last backup)', w: 3 }],
    rows: nasHasFiles ? nasProt.map(r => [r[0], r[1], r[2]]) : nasProt.map(r => [r[0], r[1]]) });
  // Unprotected computers are reported as counts only (Workload protection table and findings).
  const agentProtected = agentRows.filter(a => a.hasBackup);
  if (agentProtected.length) wlBlocks.push({ type: 'table', deckLimit: 8, title: `Protected agent computers (${agentProtected.length} of ${agentRows.length})`, columns: [{ h: 'Computer', w: 3 }, { h: 'Protection group', w: 2.6 }, { h: 'Operating system', w: 2.6 }, { h: 'State', w: 1.4 }, { h: 'Agent', w: 1.6 }],
    rows: agentProtected.sort((a, b) => a.name.localeCompare(b.name)).map(a => [a.name + (a.reboot ? ' (reboot pending)' : ''), a.group, a.os, /online/i.test(a.state) ? tone(a.state, 'good') : tone(a.state, 'warn'), /^installed$/i.test(a.agent) ? a.agent : tone(a.agent, 'warn')]) });
  if (VMP.all.length) {
    wlBlocks.unshift({ type: 'table', title: 'Workload protection coverage', columns: [{ h: 'Workload', w: 3.4 }, { h: 'In inventory', w: 1.3, a: 'r' }, { h: 'Protected', w: 1.3, a: 'r' }, { h: 'Not protected', w: 1.5, a: 'r' }, { h: '…of which running', w: 1.7, a: 'r' }, { h: 'Coverage', w: 1.3, a: 'r' }],
      rows: VMP.all.map(x => { const pct = x.total ? Math.round(x.protectedCount / x.total * 1000) / 10 : 0;
        return [x.label, String(x.total), String(x.protectedCount), x.unprotected.length ? tone(String(x.unprotected.length), 'warn') : tone('0', 'good'),
          x.unprotectedOn == null ? '—' : x.unprotectedOn ? tone(String(x.unprotectedOn), 'bad') : '0', tone(pct + '%', pct >= 95 ? 'good' : pct >= 70 ? 'warn' : 'bad')]; }) });
  }
  wlBlocks.push({ type: 'note', text: VMP.available ? 'Protected counts are unique objects found in backups. VM totals come from the VBR inventory of the managed vCenter and Hyper-V servers; a VM counts as protected when it has a backup (matched by VM ID or name), a replica, or a Veeam Agent backup of its guest OS (matched by name). Replica VMs and templates are not counted.' : 'Counts are unique protected objects found in backups. Managed vCenter / Hyper-V hosts are infrastructure connections, not VM totals; unprotected VMs are not inferred.' });
  sections.push({ id: 'workloads', title: 'Protected Workloads', tiles: [{ label: 'Protected objects', value: String(protectedTotal) }, ...workloads.filter(w => w[1] > 0).map(w => ({ label: w[0], value: String(w[1]) })), { label: 'Restore points', value: String(points.length) }], blocks: wlBlocks });
  if (rpoRows.length) sections.push({ id: 'rpo', title: 'Restore Point Age (RPO)', subtitle: 'Latest restore point per protected object', tiles: [
      { label: 'Objects checked', value: String(rpoRows.length) },
      { label: 'Within 24 hours', value: String(rpoOk.length), tone: 'good' },
      { label: '1 – 7 days old', value: String(rpoWarn.length), tone: rpoWarn.length ? 'warn' : undefined },
      { label: 'Older / none (7 d+)', value: String(rpoBad.length), tone: rpoBad.length ? 'bad' : 'good' }
    ], blocks: [
      { type: 'table', deckLimit: 10, title: 'Protected objects by restore point age', columns: [{ h: 'Object', w: 4 }, { h: 'Platform', w: 2.2 }, { h: 'Latest restore point', w: 2.6 }, { h: 'Age', w: 1.4, a: 'r' }, { h: 'Status', w: 2 }],
        rows: rpoRows.map(r => [r.name, r.platform, r.latest ? reportDateTime(r.latest) : '—', reportAge(r.hours), r.status === 'ok' ? tone('Within 24 h', 'good') : r.status === 'warn' ? tone('1–7 days', 'warn') : r.status === 'bad' ? tone('Older than 7 days', 'bad') : tone('None in last 8 days', 'bad')]) },
      { type: 'note', text: rpRecentOk ? 'Based on all restore points created in the last 8 days (up to 5,000). Thresholds: 24 hours and 7 days.' : 'Based on the 200 most recent restore points only — objects with older points may appear as "None". Thresholds: 24 hours and 7 days.' }
    ] });
  sections.push({ id: 'jobs', title: 'Backup Jobs', tiles: [
      { label: 'Jobs', value: String(jobRows.length) },
      { label: 'Last result failed', value: String(jobsFailed.length), tone: jobsFailed.length ? 'bad' : 'good' },
      { label: 'Last result warning', value: String(jobsWarn.length), tone: jobsWarn.length ? 'warn' : 'good' },
      { label: 'Backup chains', value: String(backups.length) }
    ], blocks: [{ type: 'table', deckLimit: 10, title: 'Job overview', columns: [{ h: 'Job', w: 3.2 }, { h: 'Type', w: 2.5 }, { h: 'Platform', w: 2 }, { h: 'Last result', w: 1.6 }, { h: 'Last run', w: 2.3 }, { h: 'Objects', w: 1.2, a: 'r' }, { h: 'Points', w: 1.1, a: 'r' }, { h: 'App-aware', w: 1.4, a: 'c' }, { h: 'Indexing', w: 1.3, a: 'c' }],
      rows: jobRows.map(j => [j.name + (j.disabled ? ' (disabled)' : ''), j.type, j.platform, tone(j.lastResult, resultTone(j.lastResult)), fdt(j.lastRun), j.objects || '—', j.points ?? '—', j.app, j.index]), empty: 'No jobs returned' },
      ...(jobCfgRows.length ? [{ type: 'table', deckLimit: 10, title: 'Job settings review', columns: [{ h: 'Job', w: 3.2 }, { h: 'Schedule', w: 1.4, a: 'c' }, { h: 'Retention', w: 1.9 }, { h: 'GFS', w: 1, a: 'c' }, { h: 'Full backups', w: 1.8 }, { h: 'Health check', w: 1.5, a: 'c' }, { h: 'Encryption', w: 1.5, a: 'c' }, { h: 'App-aware', w: 1.4, a: 'c' }],
        rows: jobCfgRows.map(x => {
          const yn = (v, badTone = 'warn') => v === true ? tone('On', 'good') : v === false ? tone('Off', badTone) : tone('—', 'muted');
          const full = x.synth === undefined && x.active === undefined ? tone('—', 'muted') : x.synth || x.active ? tone([x.synth ? 'Synthetic' : '', x.active ? 'Active' : ''].filter(Boolean).join(' + '), 'good') : tone('None', 'warn');
          const ret = Number.isFinite(x.retQ) && x.retQ > 0 ? tone(`${x.retQ} ${x.retT}`, x.retQ < 7 && !x.gfs ? 'warn' : 'good') : tone('—', 'muted');
          return [x.name, x.scheduled === true ? tone('Yes', 'good') : x.scheduled === false ? tone('Manual', 'warn') : tone('—', 'muted'), ret, x.gfs ? tone('On', 'good') : tone('Off', 'muted'), full, yn(x.health), x.offsite ? yn(x.enc, 'bad') : yn(x.enc, 'muted'), x.app === undefined ? tone('n/a', 'muted') : yn(x.app, 'muted')];
        }) }] : []),
      ...(durRows.length ? [{ type: 'table', deck: false, title: 'Backup duration (last run vs 30-day average)', columns: [{ h: 'Job', w: 3.5 }, { h: 'Runs', w: 1, a: 'r' }, { h: 'Average', w: 1.6, a: 'r' }, { h: 'Last run', w: 1.6, a: 'r' }, { h: 'Change', w: 1.3, a: 'r' }, { h: 'Last started', w: 2.2 }],
        rows: durRows.slice().sort((a, b) => (b.lastDur / b.avgDur) - (a.lastDur / a.avgDur)).slice(0, 25).map(e => { const ch = Math.round((e.lastDur / e.avgDur - 1) * 100); return [e.name, e.runs, fmtDur(e.avgDur), fmtDur(e.lastDur), tone((ch > 0 ? '+' : '') + ch + '%', slowJobs.includes(e) ? 'warn' : 'muted'), fdt(e.last)]; }) }] : []),
      { type: 'note', text: 'Detailed per-job guest-processing and advanced settings are available in the interactive dashboard and the HTML export.' }] });
  if (replicas.length) sections.push({ id: 'replication', title: 'Replication', tiles: [{ label: 'Replicas', value: String(replicas.length) }, { label: 'Replica restore points', value: String(L(DATA.replicaPoints).length) }],
    blocks: [{ type: 'table', title: 'Replicas', columns: [{ h: 'Replica', w: 3 }, { h: 'Platform', w: 2 }, { h: 'State', w: 1.6 }, { h: 'Source', w: 2.4 }, { h: 'Target', w: 2.4 }], rows: replicas.map(r => [r.name || r.vmName || '—', reportText(r.platformName || r.platform || r.type), reportText(r.state || r.status), r.sourceName || r.source?.name || '—', r.targetName || r.target?.name || '—']) }] });
  sections.push({ id: 'sessions', title: 'Backup Session History', subtitle: sessWindow, tiles: [
      { label: 'Backup sessions', value: sessCount.toLocaleString('en-US'), sub: sessCount > sDone ? `${sDone.toLocaleString('en-US')} completed · ${(sessCount - sDone).toLocaleString('en-US')} running` : 'all completed' },
      { label: 'Success rate', value: successRate === null ? '—' : successRate + '%', tone: successRate === null ? undefined : successRate >= 95 ? 'good' : successRate >= 85 ? 'warn' : 'bad' },
      { label: 'Success', value: sOk.toLocaleString('en-US'), tone: 'good' },
      { label: 'Warning', value: sWarn.toLocaleString('en-US'), tone: sWarn ? 'warn' : undefined },
      { label: 'Failed', value: sFail.toLocaleString('en-US'), tone: sFail ? 'bad' : undefined }
    ], blocks: [
      { type: 'chart', title: `Daily backup session results — ${days.length} days`, days },
      { type: 'table', deckLimit: 6, title: 'Results by job', columns: [{ h: 'Job', w: 4 }, { h: 'Type', w: 2.4 }, { h: 'Runs', w: 1, a: 'r' }, { h: 'Success', w: 1.1, a: 'r' }, { h: 'Warning', w: 1.1, a: 'r' }, { h: 'Failed', w: 1, a: 'r' }, { h: 'Rate', w: 1, a: 'r' }, { h: 'Last result', w: 1.4 }],
        rows: perJobRows.map(e => { const d = e.ok + e.warn + e.fail, r = pct(e.ok, d); const jt = jobs.find(j => lc(j.name) === lc(e.name)); return [e.deleted ? `${e.name} (deleted)` : e.name, jt ? jobTypeLabel(jt.type) : jobTypeLabel(e.type), e.total, e.ok, e.warn ? tone(e.warn, 'warn') : 0, e.fail ? tone(e.fail, 'bad') : 0, r === null ? '—' : tone(r + '%', r >= 95 ? 'good' : r >= 85 ? 'warn' : 'bad'), tone(e.lastResult, resultTone(e.lastResult))]; }), empty: 'No sessions returned' },
      { type: 'table', deckLimit: 5, title: 'Recent warnings & failures (repeats grouped)', columns: [{ h: 'Job', w: 3 }, { h: 'Result', w: 1.1 }, { h: 'Times', w: 0.8 }, { h: 'Latest', w: 1.9 }, { h: 'Message', w: 5.2 }],
        rows: problemGroups.map(g => [g.name, tone(g.result, resultTone(g.result)), String(g.count), fdt(g.latest), g.msg || '—']), empty: 'No warnings or failures in the collected sessions' },
      { type: 'note', text: sessNote }
    ] });
  sections.push({ id: 'malware', title: 'Malware Detection', tiles: malware.length ? [{ label: 'Events', value: String(malware.length), tone: 'bad' }, { label: 'Affected machines', value: String(Object.keys(malByMachine).length), tone: 'warn' }, ...Object.entries(malBySev).map(([k, v]) => ({ label: k, value: String(v) }))] : [{ label: 'Events', value: '0', tone: 'good' }],
    blocks: malware.length ? [{ type: 'table', title: 'Affected machines', columns: [{ h: 'Machine', w: 4 }, { h: 'Events', w: 1, a: 'r' }, { h: 'Severity', w: 2 }, { h: 'Detection type', w: 2.5 }, { h: 'Latest detection', w: 2.2 }],
      rows: Object.entries(malByMachine).sort((a, b) => b[1].n - a[1].n).map(([m, r]) => [m, r.n, [...r.sev].join(', '), [...r.types].join(', ') || '—', fdt(r.last)]) }] : [{ type: 'note', text: 'No malware detection events were reported by Veeam Backup & Replication.' }] });

  const coverage = ['Source: Veeam Backup & Replication REST API' + (DATA._apiVersion ? ` (revision ${DATA._apiVersion})` : '') + '. Read-only; no agents, scripts or database queries.',
    'Values the API does not return are shown as "Not reported" and are never estimated. Agent "Backup found" matches discovered computer names against backed-up objects.',
    'Tape infrastructure and CDP policies are not covered by the REST endpoints used.',
    'Credential names, user names, passwords and secrets are never included in this report.',
    sessNote];

  return {
    meta: { server, version: si.buildVersion || si.buildNumber || '—', os: si.platform || si.osType || '—', generated: reportDateTime(new Date()), tool: 'VeeamScope Rev66', customer: String(details.customer || '').trim(), preparedBy: String(details.preparedBy || '').trim(), logo: details.logo || null, edition: reportText(lic.edition) },
    overall, healthScore, scoreTone, biggestRisk, sevCount: { High: sevCount('High'), Medium: sevCount('Medium'), Low: sevCount('Low') },
    kpis: [
      { label: 'Backup success rate', value: successRate === null ? '—' : successRate + '%', sub: `${sDone.toLocaleString('en-US')} completed sessions, 30 days`, tone: successRate === null ? undefined : successRate >= 95 ? 'good' : successRate >= 85 ? 'warn' : 'bad' },
      { label: 'Failed / warning sessions', value: `${sFail} / ${sWarn}`, sub: SS ? 'last 30 days' : 'in collected sessions', tone: sFail ? 'bad' : sWarn ? 'warn' : 'good' },
      { label: 'Backup jobs', value: String(jobRows.length), sub: `${jobsFailed.length} failed · ${jobsWarn.length} warning`, tone: jobsFailed.length ? 'bad' : undefined },
      { label: 'Protected objects', value: String(protectedTotal), sub: `${points.length} restore points` },
      { label: 'Repository capacity used', value: capUsedPct === null ? '—' : capUsedPct + '%', sub: `${fbytes(freeTotal)} free of ${fbytes(capTotal)} (disk)`, tone: capUsedPct === null ? undefined : capUsedPct >= 85 ? 'bad' : capUsedPct >= 75 ? 'warn' : 'good' },
      { label: 'Immutable storage', value: immutableAny ? 'Yes' : 'No', sub: `${repoRows.filter(r => r.immutable).length} of ${repoRows.length} repositories`, tone: immutableAny ? 'good' : 'bad' },
      { label: 'Malware events', value: String(malware.length), sub: `${Object.keys(malByMachine).length} machine(s)${malware.length ? `, ${malRecentN} in last 14 days` : ''}`, tone: malRecentN ? 'bad' : malware.length ? 'warn' : 'good' },
      { label: 'License', value: daysLeft === null ? reportText(lic.status) : daysLeft + ' days', sub: daysLeft === null ? reportText(lic.edition) : 'until expiry', tone: daysLeft === null ? undefined : daysLeft < 30 ? 'bad' : daysLeft < 90 ? 'warn' : 'good' }
    ],
    findings, passed, sections, coverage, actions: findings.map(f => ({ sev: f.sev, area: f.area, action: f.rec, finding: f.title }))
  };
}

// ── PowerPoint export ───────────────────────────────────────────────────────
function exportPowerPointWith(details = {}) {
  if (!Object.keys(DATA).length || !DATA.sessions) { alert('Please connect to VBR and load the dashboard data before exporting.'); return; }
  try {
    const M = buildHealthModel(details);
    const esc = v => String(v ?? '—').replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F￾￿]/g, '').replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(^|[^\uD800-\uDBFF])[\uDC00-\uDFFF]/g, '$1').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&apos;');
    const W = 12192000, H = 6858000, X0 = 560000, CW = W - 2 * X0, TOP = 1400000, BOTTOM = H - 560000;
    const C = { navy: '102A3A', navy2: '173B4B', teal: '00A58A', ink: '203746', muted: '6B7F8C', bg: 'F3F6F8', line: 'DDE5E9', white: 'FFFFFF', head: '1D3A4A', band: 'F7FAFB' };
    const TONE = { good: '1E8E5A', warn: 'C77700', bad: 'C62828', muted: '7C8D97', info: '2F6F9F' };
    const SEV = { High: 'C62828', Medium: 'C77700', Low: '2F6F9F' };
    const cellV = c => (c && typeof c === 'object' && 'v' in c) ? c : { v: c === null || c === undefined || c === '' ? '—' : String(c) };
    const fit = (s, chars) => { s = String(s); return s.length > chars ? s.slice(0, Math.max(1, chars - 1)) + '…' : s; };
    const slides = [];
    let curShapes = null, nid = 2;
    const newSlide = (bg = C.bg) => { curShapes = []; nid = 2; slides.push({ shapes: curShapes, bg, rels: [] }); };
    const run = (t, sz, color, bold) => `<a:r><a:rPr lang="en-US" sz="${sz}" b="${bold ? 1 : 0}" dirty="0"><a:solidFill><a:srgbClr val="${color}"/></a:solidFill><a:latin typeface="Aptos"/><a:cs typeface="Aptos"/></a:rPr><a:t>${esc(t)}</a:t></a:r>`;
    const text = (t, x, y, w, h, o = {}) => {
      const sz = o.sz || 1200, color = o.color || C.ink, algn = o.align || 'l', anchor = o.anchor || 't';
      const paras = (Array.isArray(t) ? t : [t]).map(p => `<a:p><a:pPr algn="${algn}"/>${run(p, sz, color, !!o.bold)}</a:p>`).join('');
      const id = nid++;
      curShapes.push(`<p:sp><p:nvSpPr><p:cNvPr id="${id}" name="Text ${id}"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="${Math.round(x)}" y="${Math.round(y)}"/><a:ext cx="${Math.round(w)}" cy="${Math.round(h)}"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/></p:spPr><p:txBody><a:bodyPr wrap="square" lIns="0" tIns="0" rIns="0" bIns="0" anchor="${anchor}"><a:normAutofit/></a:bodyPr><a:lstStyle/>${paras}</p:txBody></p:sp>`);
    };
    const rect = (x, y, w, h, fill, o = {}) => {
      const id = nid++;
      const ln = o.line ? `<a:ln w="9525"><a:solidFill><a:srgbClr val="${o.line}"/></a:solidFill></a:ln>` : '<a:ln><a:noFill/></a:ln>';
      curShapes.push(`<p:sp><p:nvSpPr><p:cNvPr id="${id}" name="Shape ${id}"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="${Math.round(x)}" y="${Math.round(y)}"/><a:ext cx="${Math.round(w)}" cy="${Math.round(h)}"/></a:xfrm><a:prstGeom prst="${o.geom || 'rect'}"><a:avLst/></a:prstGeom><a:solidFill><a:srgbClr val="${fill}"/></a:solidFill>${ln}</p:spPr></p:sp>`);
    };
    const tcell = (t, o) => {
      const lnNone = side => `<a:${side} w="0"><a:noFill/></a:${side}>`;
      return `<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p><a:pPr algn="${o.align || 'l'}"/>${run(t, o.sz || 900, o.color || C.ink, !!o.bold)}</a:p></a:txBody><a:tcPr marL="72000" marR="72000" marT="36000" marB="36000" anchor="ctr">${lnNone('lnL')}${lnNone('lnR')}${lnNone('lnT')}<a:lnB w="6350"><a:solidFill><a:srgbClr val="${C.line}"/></a:solidFill></a:lnB><a:solidFill><a:srgbClr val="${o.fill || C.white}"/></a:solidFill></a:tcPr></a:tc>`;
    };
    // Native, editable PowerPoint table. Text is trimmed to one line per row so rows never grow off the slide.
    const table = (x, y, w, columns, rows, o = {}) => {
      const rowH = o.rowH || 285000, headH = 300000, lines = o.lines || 1;
      const tw = columns.reduce((n, c) => n + c.w, 0);
      const widths = columns.map(c => Math.floor(w * c.w / tw)); widths[widths.length - 1] += w - widths.reduce((a, b) => a + b, 0);
      const chars = widths.map(cw => Math.max(4, Math.floor((cw - 144000) / 56000) * lines));
      const head = `<a:tr h="${headH}">${columns.map((c, i) => tcell(fit(c.h, chars[i]), { bold: true, color: C.white, fill: C.head, sz: 850, align: c.a === 'r' ? 'r' : c.a === 'c' ? 'ctr' : 'l' })).join('')}</a:tr>`;
      const body = rows.map((r, ri) => `<a:tr h="${rowH}">${columns.map((c, i) => { const cv = cellV(r[i]); const t = o.sevCol === i ? { color: C.white, fill: SEV[cv.v] || C.muted, bold: true } : { color: cv.tone ? TONE[cv.tone] : C.ink, bold: !!cv.tone && cv.tone !== 'muted', fill: ri % 2 ? C.band : C.white }; return tcell(fit(cv.v, chars[i]), { ...t, sz: o.sz || 900, align: o.sevCol === i ? 'ctr' : c.a === 'r' ? 'r' : c.a === 'c' ? 'ctr' : 'l' }); }).join('')}</a:tr>`).join('');
      const id = nid++, h = headH + rows.length * rowH;
      curShapes.push(`<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="${id}" name="Table ${id}"/><p:cNvGraphicFramePr><a:graphicFrameLocks noGrp="1"/></p:cNvGraphicFramePr><p:nvPr/></p:nvGraphicFramePr><p:xfrm><a:off x="${Math.round(x)}" y="${Math.round(y)}"/><a:ext cx="${Math.round(w)}" cy="${h}"/></p:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl><a:tblPr firstRow="1" bandRow="1"/><a:tblGrid>${widths.map(cw => `<a:gridCol w="${cw}"/>`).join('')}</a:tblGrid>${head}${body}</a:tbl></a:graphicData></a:graphic></p:graphicFrame>`);
      return h;
    };
    const header = (title, kicker, sub) => {
      newSlide(C.bg);
      rect(0, 0, W, 1080000, C.navy); rect(0, 0, 120000, 1080000, C.teal);
      text(kicker || 'VEEAM HEALTH CHECK', X0, 230000, 8000000, 200000, { sz: 800, color: '8FB8C4', bold: true });
      text(title, X0, 470000, 8800000, 420000, { sz: 2200, color: C.white, bold: true });
      if (sub) text(sub, W - X0 - 4000000, 560000, 4000000, 260000, { sz: 1000, color: 'B7C8D0', align: 'r' });
    };
    const tiles = (list, y, h = 820000) => {
      const n = Math.min(list.length, 6), gap = 140000, tw = (CW - gap * (n - 1)) / n;
      list.slice(0, 6).forEach((t, i) => {
        const x = X0 + i * (tw + gap);
        rect(x, y, tw, h, C.white, { line: C.line }); rect(x, y, tw, 50000, t.tone ? TONE[t.tone] : C.teal);
        text(String(t.label).toUpperCase(), x + 140000, y + 150000, tw - 280000, 180000, { sz: 750, color: C.muted, bold: true });
        const v = String(t.value ?? '—');
        text(v, x + 140000, y + 360000, tw - 280000, 380000, { sz: v.length > 14 ? 1200 : v.length > 9 ? 1500 : 2000, color: t.tone ? TONE[t.tone] : C.ink, bold: true });
      });
      return h;
    };
    const blockTitle = (t, y) => { text(t, X0, y, CW, 230000, { sz: 1100, color: C.ink, bold: true }); return 290000; };

    // 1. Cover
    newSlide(C.navy);
    rect(0, 0, W, H, C.navy); rect(0, 0, 160000, H, C.teal); rect(8300000, 0, W - 8300000, H, C.navy2);
    text('VEEAMSCOPE  ·  BACKUP INFRASTRUCTURE ASSESSMENT', 850000, 900000, 7200000, 260000, { sz: 1000, color: '8FB8C4', bold: true });
    text('Veeam Backup & Replication', 850000, 1900000, 7300000, 560000, { sz: 3000, color: C.white, bold: true });
    text('Health Check Report', 850000, 2500000, 7300000, 560000, { sz: 3000, color: C.white, bold: true });
    rect(850000, 3350000, 900000, 50000, C.teal);
    const coverMeta = [M.meta.customer ? ['PREPARED FOR', M.meta.customer] : null, ['BACKUP SERVER', M.meta.server], ['VBR VERSION', M.meta.version], ['GENERATED', M.meta.generated], M.meta.preparedBy ? ['PREPARED BY', M.meta.preparedBy] : null].filter(Boolean);
    coverMeta.forEach(([k, v], i) => {
      const cx = 850000 + (i % 2) * 3700000, cy = 3700000 + Math.floor(i / 2) * 640000;
      text(k, cx, cy, 3500000, 180000, { sz: 800, color: '8FB8C4', bold: true });
      text(fit(v, 34), cx, cy + 210000, 3500000, 300000, { sz: 1400, color: C.white, bold: true });
    });
    let logoImg = null;
    if (M.meta.logo && M.meta.logo.dataUrl) {
      const mm = /^data:image\/(png|jpeg);base64,(.+)$/.exec(M.meta.logo.dataUrl);
      if (mm) {
        const bin = atob(mm[2]); const bytes = new Uint8Array(bin.length); for (let k = 0; k < bin.length; k++) bytes[k] = bin.charCodeAt(k);
        logoImg = { ext: mm[1] === 'png' ? 'png' : 'jpeg', bytes };
        const bw = 2800000, bh = 900000, pad = 110000, ar = (M.meta.logo.w || 3) / (M.meta.logo.h || 1);
        let iw = bw - 2 * pad, ih = iw / ar; if (ih > bh - 2 * pad) { ih = bh - 2 * pad; iw = ih * ar; }
        rect(8800000, 380000, bw, bh, C.white, { geom: 'roundRect' });
        const id = nid++;
        curShapes.push(`<p:pic><p:nvPicPr><p:cNvPr id="${id}" name="Customer logo"/><p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed="rId2"/><a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr><a:xfrm><a:off x="${Math.round(8800000 + (bw - iw) / 2)}" y="${Math.round(380000 + (bh - ih) / 2)}"/><a:ext cx="${Math.round(iw)}" cy="${Math.round(ih)}"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>`);
        slides[0].rels.push(`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/logo.${logoImg.ext}"/>`);
      }
    }
    text('CONFIDENTIAL  ·  ' + M.meta.tool, 850000, 6300000, 7000000, 200000, { sz: 800, color: '8FB8C4', bold: true });
    text('HEALTH SCORE', 8800000, 1450000, 1400000, 200000, { sz: 800, color: '8FB8C4', bold: true });
    text(String(M.healthScore), 8800000, 1680000, 900000, 700000, { sz: 3600, color: TONE[M.scoreTone], bold: true, anchor: 'ctr' });
    text('/ 100', 9450000, 1680000, 600000, 700000, { sz: 1100, color: 'B7C8D0', anchor: 'ctr' });
    text('OVERALL STATUS', 10250000, 1450000, 1500000, 200000, { sz: 800, color: '8FB8C4', bold: true });
    rect(10250000, 1770000, 1500000, 520000, TONE[M.overall.tone], { geom: 'roundRect' });
    text(M.overall.label, 10250000, 1770000, 1500000, 520000, { sz: 1100, color: C.white, bold: true, align: 'ctr', anchor: 'ctr' });
    if (M.biggestRisk) {
      text('BIGGEST RISK', 850000, 5600000, 3000000, 180000, { sz: 800, color: '8FB8C4', bold: true });
      text(fit(`${M.biggestRisk.title} — ${M.biggestRisk.detail}`, 140), 850000, 5790000, 7400000, 400000, { sz: 1000, color: C.white, bold: true });
    }
    text('Read-only assessment through the VBR REST API — no changes were made and no credentials were stored.', 850000, 6500000, 7400000, 180000, { sz: 750, color: '8FB8C4' });
    [['High', M.sevCount.High], ['Medium', M.sevCount.Medium], ['Low', M.sevCount.Low]].forEach(([k, v], i) => {
      const y = 2750000 + i * 700000;
      rect(8800000, y, 80000, 520000, SEV[k]);
      text(String(v), 9050000, y, 900000, 520000, { sz: 2600, color: C.white, bold: true, anchor: 'ctr' });
      text(k + ' priority findings', 9900000, y, 2000000, 520000, { sz: 1000, color: 'B7C8D0', anchor: 'ctr' });
    });

    // 2. Executive summary
    header('Executive Summary', 'OVERVIEW', `Health score ${M.healthScore}/100  ·  ` + M.meta.server + '  ·  ' + M.meta.version);
    M.kpis.forEach((k, i) => {
      const col = i % 4, row = Math.floor(i / 4), gap = 140000, tw = (CW - gap * 3) / 4, th = 1000000;
      const x = X0 + col * (tw + gap), y = TOP + row * (th + gap);
      rect(x, y, tw, th, C.white, { line: C.line }); rect(x, y, 50000, th, k.tone ? TONE[k.tone] : C.teal);
      text(k.label.toUpperCase(), x + 180000, y + 140000, tw - 300000, 180000, { sz: 750, color: C.muted, bold: true });
      text(k.value, x + 180000, y + 350000, tw - 300000, 400000, { sz: k.value.length > 10 ? 1600 : 2200, color: k.tone ? TONE[k.tone] : C.ink, bold: true });
      text(k.sub, x + 180000, y + 760000, tw - 300000, 180000, { sz: 800, color: C.muted });
    });
    {
      let y = TOP + 2 * 1140000 + 120000;
      y += blockTitle(M.findings.length ? `Key findings  (${M.findings.length})` : 'Key findings', y);
      const top = M.findings.slice(0, 4);
      if (!top.length) text('No issues were detected by the automated checks.', X0, y, CW, 300000, { sz: 1100, color: TONE.good, bold: true });
      top.forEach((f, i) => {
        const fy = y + i * 330000;
        rect(X0, fy + 40000, 780000, 230000, SEV[f.sev], { geom: 'roundRect' });
        text(f.sev.toUpperCase(), X0, fy + 40000, 780000, 230000, { sz: 750, color: C.white, bold: true, align: 'ctr', anchor: 'ctr' });
        text(fit(`${f.title} — ${f.detail}`, 150), X0 + 920000, fy + 40000, CW - 920000, 230000, { sz: 1000, color: C.ink, anchor: 'ctr' });
      });
      if (M.passed.length) {
        const py = y + Math.max(1, top.length) * 330000 + 120000;
        text(fit(`✓  ${M.passed.length} checks passed: ${M.passed.map(c => c.title).join(' · ')}`, 230), X0, py, CW, 420000, { sz: 900, color: TONE.good });
      }
    }

    // 3. Findings & recommendations (paginated)
    const fRows = M.findings.map(f => [f.sev, `${f.title}: ${f.detail}`, f.rec, ' ', ' ']);
    const fCols = [{ h: 'Priority', w: 0.9 }, { h: 'Finding', w: 3.4 }, { h: 'Recommended action', w: 5.0 }, { h: 'Owner', w: 1.2 }, { h: 'Due', w: 1.0 }];
    const perF = 8;
    if (!fRows.length) { header('Findings & Action Plan', 'ASSESSMENT'); text('No issues were detected by the automated checks.', X0, TOP, CW, 400000, { sz: 1400, color: TONE.good, bold: true }); }
    for (let k = 0; k < fRows.length; k += perF) {
      header('Findings & Action Plan' + (k ? ' (cont.)' : ''), 'ASSESSMENT', `${M.sevCount.High} high · ${M.sevCount.Medium} medium · ${M.sevCount.Low} low`);
      table(X0, TOP, CW, fCols, fRows.slice(k, k + perF), { rowH: 530000, lines: 2, sz: 900, sevCol: 0 });
    }

    // 4. Sections — tiles, key/value panels and paginated tables
    M.sections.forEach(sec => {
      header(sec.title, 'DETAILS', sec.subtitle);
      let y = TOP;
      if (sec.tiles?.length) y += tiles(sec.tiles, y) + 220000;
      const kvs = sec.blocks.filter(b => b.type === 'kv');
      if (kvs.length) {
        const gap = 220000, pw = (CW - gap * (kvs.length - 1)) / kvs.length, rh = 300000;
        const maxRows = Math.max(...kvs.map(b => b.rows.length));
        kvs.forEach((b, i) => {
          const x = X0 + i * (pw + gap);
          text(b.title, x, y, pw, 230000, { sz: 1100, bold: true });
          b.rows.forEach((r, j) => {
            const ry = y + 290000 + j * rh, cv = cellV(r[1]);
            rect(x, ry, pw, rh, j % 2 ? C.band : C.white, { line: C.line });
            text(r[0], x + 120000, ry, pw * 0.42, rh, { sz: 900, color: C.muted, anchor: 'ctr' });
            text(fit(cv.v, 48), x + pw * 0.44, ry, pw * 0.54, rh, { sz: 950, color: cv.tone ? TONE[cv.tone] : C.ink, bold: true, anchor: 'ctr' });
          });
        });
        y += 290000 + maxRows * rh + 220000;
      }
      sec.blocks.filter(b => b.type !== 'kv' && b.deck !== false).forEach(b => {
        if (b.type === 'chart') {
          const ch = 1550000;
          if (y + 290000 + ch > BOTTOM) { header(sec.title + ' (cont.)', 'DETAILS', sec.subtitle); y = TOP; }
          y += blockTitle(b.title, y);
          [['Success', TONE.good], ['Warning', TONE.warn], ['Failed', TONE.bad]].forEach(([k, c], i) => { const lx = W - X0 - 3000000 + i * 1000000; rect(lx, y - 230000, 130000, 130000, c); text(k, lx + 180000, y - 260000, 800000, 190000, { sz: 800, color: C.muted }); });
          const n = b.days.length, max = Math.max(1, ...b.days.map(d => d.ok + d.warn + d.fail));
          const plotX = X0 + 450000, plotW = CW - 450000, plotH = ch - 360000, base = y + plotH;
          rect(plotX, y, plotW, 6350, C.line); rect(plotX, y + plotH / 2, plotW, 6350, C.line); rect(plotX, base, plotW, 9525, C.muted);
          text(String(max), X0, y - 80000, 380000, 170000, { sz: 750, color: C.muted, align: 'r' });
          text(String(Math.round(max / 2)), X0, y + plotH / 2 - 80000, 380000, 170000, { sz: 750, color: C.muted, align: 'r' });
          const step = plotW / n, bw = step * 0.66;
          b.days.forEach((d, i) => {
            let top = base; const x = plotX + i * step + (step - bw) / 2;
            [['ok', TONE.good], ['warn', TONE.warn], ['fail', TONE.bad]].forEach(([k, c]) => { const v = d[k]; if (!v) return; const hh = Math.max(15000, plotH * v / max); top -= hh; rect(x, top, bw, hh, c); });
            if (i % 5 === 0 || i === n - 1) text(reportDate(d.date).slice(0, 6), plotX + i * step - 200000, base + 70000, step + 400000, 170000, { sz: 700, color: C.muted, align: 'ctr' });
          });
          y += ch + 140000; return;
        }
        if (b.type === 'note') {
          if (y + 300000 > BOTTOM) return;
          text(b.text, X0, y, CW, 300000, { sz: 850, color: C.muted }); y += 340000; return;
        }
        const rowH = 285000;
        let rows = b.rows.length ? b.rows : [[b.empty || 'None'].concat(Array(b.columns.length - 1).fill(''))];
        const hidden = b.deckLimit && rows.length > b.deckLimit ? rows.length - b.deckLimit : 0;
        if (hidden) rows = rows.slice(0, b.deckLimit);
        while (rows.length) {
          const fullRows = Math.floor((BOTTOM - TOP - 290000 - 300000) / rowH);
          let fitRows = Math.floor((BOTTOM - y - 290000 - 300000) / rowH);
          if (fitRows < 3 || (rows.length > fitRows && rows.length <= fullRows && y > TOP)) { header(sec.title + ' (cont.)', 'DETAILS', sec.subtitle); y = TOP; fitRows = Math.floor((BOTTOM - y - 290000 - 300000) / rowH); }
          const part = rows.slice(0, fitRows); rows = rows.slice(fitRows);
          y += blockTitle(b.title + (part.length < b.rows.length && part[0] !== b.rows[0] ? ' (cont.)' : ''), y);
          y += table(X0, y, CW, b.columns, part, { rowH }) + 260000;
          if (rows.length) { header(sec.title + ' (cont.)', 'DETAILS', sec.subtitle); y = TOP; }
        }
        if (hidden) { text(`+ ${hidden} more row(s) — the full list is in the PDF report.`, X0, y - 200000, CW, 200000, { sz: 800, color: C.muted }); y += 80000; }
      });
    });

    // 5. Scope & method
    header('Scope & Method', 'APPENDIX');
    M.coverage.forEach((c, i) => { const y = TOP + i * 520000; rect(X0, y, CW, 440000, C.white, { line: C.line }); rect(X0, y, 50000, 440000, C.teal); text(c, X0 + 220000, y, CW - 400000, 440000, { sz: 1100, anchor: 'ctr' }); });

    // Footers (page numbers known only now)
    slides.forEach((s, i) => {
      if (i === 0) return;
      curShapes = s.shapes; nid = 1000;
      rect(X0, H - 400000, CW, 9525, C.line);
      text(M.meta.tool + '  ·  ' + M.meta.server + '  ·  Confidential', X0, H - 320000, 8000000, 180000, { sz: 750, color: C.muted });
      text(`${i + 1} / ${slides.length}`, W - X0 - 1500000, H - 320000, 1500000, 180000, { sz: 750, color: C.teal, bold: true, align: 'r' });
    });

    const NS = 'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"';
    const XH = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
    const grp = '<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>';
    const REL = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
    const files = {};
    const isoNow = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
    files['[Content_Types].xml'] = `${XH}<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>${logoImg ? `<Default Extension="${logoImg.ext}" ContentType="image/${logoImg.ext}"/>` : ''}<Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/><Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/><Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/><Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/><Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>${slides.map((_, i) => `<Override PartName="/ppt/slides/slide${i + 1}.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/>`).join('')}</Types>`;
    files['_rels/.rels'] = `${XH}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="${REL}/officeDocument" Target="ppt/presentation.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="${REL}/extended-properties" Target="docProps/app.xml"/></Relationships>`;
    files['docProps/core.xml'] = `${XH}<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:dcmitype="http://purl.org/dc/dcmitype/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><dc:title>${esc('Veeam Health Check - ' + M.meta.server)}</dc:title><dc:creator>VeeamScope</dc:creator><dcterms:created xsi:type="dcterms:W3CDTF">${isoNow}</dcterms:created><dcterms:modified xsi:type="dcterms:W3CDTF">${isoNow}</dcterms:modified></cp:coreProperties>`;
    files['docProps/app.xml'] = `${XH}<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"><Application>VeeamScope</Application><Slides>${slides.length}</Slides></Properties>`;
    // Note: sldSz has no "type" attribute — the 16:9 widescreen size is a custom size in OOXML ("wide" is invalid and triggers PowerPoint repair).
    files['ppt/presentation.xml'] = `${XH}<p:presentation ${NS} saveSubsetFonts="1"><p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst><p:sldIdLst>${slides.map((_, i) => `<p:sldId id="${256 + i}" r:id="rId${i + 3}"/>`).join('')}</p:sldIdLst><p:sldSz cx="${W}" cy="${H}"/><p:notesSz cx="6858000" cy="9144000"/><p:defaultTextStyle/></p:presentation>`;
    files['ppt/_rels/presentation.xml.rels'] = `${XH}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="${REL}/slideMaster" Target="slideMasters/slideMaster1.xml"/><Relationship Id="rId2" Type="${REL}/theme" Target="theme/theme1.xml"/>${slides.map((_, i) => `<Relationship Id="rId${i + 3}" Type="${REL}/slide" Target="slides/slide${i + 1}.xml"/>`).join('')}</Relationships>`;
    files['ppt/slideMasters/slideMaster1.xml'] = `${XH}<p:sldMaster ${NS}><p:cSld><p:bg><p:bgRef idx="1001"><a:schemeClr val="bg1"/></p:bgRef></p:bg><p:spTree>${grp}</p:spTree></p:cSld><p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/><p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst><p:txStyles><p:titleStyle/><p:bodyStyle/><p:otherStyle/></p:txStyles></p:sldMaster>`;
    files['ppt/slideMasters/_rels/slideMaster1.xml.rels'] = `${XH}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="${REL}/slideLayout" Target="../slideLayouts/slideLayout1.xml"/><Relationship Id="rId2" Type="${REL}/theme" Target="../theme/theme1.xml"/></Relationships>`;
    files['ppt/slideLayouts/slideLayout1.xml'] = `${XH}<p:sldLayout ${NS} type="blank" preserve="1"><p:cSld name="Blank"><p:spTree>${grp}</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>`;
    files['ppt/slideLayouts/_rels/slideLayout1.xml.rels'] = `${XH}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="${REL}/slideMaster" Target="../slideMasters/slideMaster1.xml"/></Relationships>`;
    const solid = '<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>';
    const lnS = w => `<a:ln w="${w}" cap="flat" cmpd="sng" algn="ctr"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/><a:miter lim="800000"/></a:ln>`;
    const eff = '<a:effectStyle><a:effectLst/></a:effectStyle>';
    files['ppt/theme/theme1.xml'] = `${XH}<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="VeeamScope"><a:themeElements><a:clrScheme name="VeeamScope"><a:dk1><a:srgbClr val="111111"/></a:dk1><a:lt1><a:srgbClr val="FFFFFF"/></a:lt1><a:dk2><a:srgbClr val="102A3A"/></a:dk2><a:lt2><a:srgbClr val="F3F6F8"/></a:lt2><a:accent1><a:srgbClr val="00A58A"/></a:accent1><a:accent2><a:srgbClr val="102A3A"/></a:accent2><a:accent3><a:srgbClr val="2F6F9F"/></a:accent3><a:accent4><a:srgbClr val="C77700"/></a:accent4><a:accent5><a:srgbClr val="C62828"/></a:accent5><a:accent6><a:srgbClr val="6B7F8C"/></a:accent6><a:hlink><a:srgbClr val="00A58A"/></a:hlink><a:folHlink><a:srgbClr val="6B7F8C"/></a:folHlink></a:clrScheme><a:fontScheme name="Aptos"><a:majorFont><a:latin typeface="Aptos Display"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont><a:minorFont><a:latin typeface="Aptos"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont></a:fontScheme><a:fmtScheme name="Office"><a:fillStyleLst>${solid}${solid}${solid}</a:fillStyleLst><a:lnStyleLst>${lnS(6350)}${lnS(12700)}${lnS(19050)}</a:lnStyleLst><a:effectStyleLst>${eff}${eff}${eff}</a:effectStyleLst><a:bgFillStyleLst>${solid}${solid}${solid}</a:bgFillStyleLst></a:fmtScheme></a:themeElements><a:objectDefaults/><a:extraClrSchemeLst/></a:theme>`;
    slides.forEach((s, i) => {
      files[`ppt/slides/slide${i + 1}.xml`] = `${XH}<p:sld ${NS}><p:cSld><p:bg><p:bgPr><a:solidFill><a:srgbClr val="${s.bg}"/></a:solidFill><a:effectLst/></p:bgPr></p:bg><p:spTree>${grp}${s.shapes.join('')}</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>`;
      files[`ppt/slides/_rels/slide${i + 1}.xml.rels`] = `${XH}<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="${REL}/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>${(s.rels || []).join('')}</Relationships>`;
    });
    if (logoImg) files[`ppt/media/logo.${logoImg.ext}`] = logoImg.bytes;

    // Minimal ZIP writer (stored, no compression) with valid DOS timestamps.
    const encoder = new TextEncoder();
    const crcTable = (() => { const t = []; for (let n = 0; n < 256; n++) { let c = n; for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1); t[n] = c >>> 0; } return t; })();
    const crc32 = b => { let c = 0xffffffff; for (let i = 0; i < b.length; i++) c = crcTable[(c ^ b[i]) & 255] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };
    const d = new Date(), dosTime = (d.getHours() << 11) | (d.getMinutes() << 5) | (d.getSeconds() >> 1), dosDate = ((d.getFullYear() - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate();
    const u16 = n => [n & 255, (n >>> 8) & 255], u32 = n => [n & 255, (n >>> 8) & 255, (n >>> 16) & 255, (n >>> 24) & 255];
    const parts = [], central = []; let offset = 0;
    for (const [name, content] of Object.entries(files)) {
      const nb = encoder.encode(name), data = typeof content === 'string' ? encoder.encode(content) : content, crc = crc32(data);
      const hdr = new Uint8Array([...u32(0x04034b50), ...u16(20), ...u16(0x0800), ...u16(0), ...u16(dosTime), ...u16(dosDate), ...u32(crc), ...u32(data.length), ...u32(data.length), ...u16(nb.length), ...u16(0), ...nb]);
      parts.push(hdr, data);
      central.push(new Uint8Array([...u32(0x02014b50), ...u16(20), ...u16(20), ...u16(0x0800), ...u16(0), ...u16(dosTime), ...u16(dosDate), ...u32(crc), ...u32(data.length), ...u32(data.length), ...u16(nb.length), ...u16(0), ...u16(0), ...u16(0), ...u16(0), ...u32(0), ...u32(offset), ...nb]));
      offset += hdr.length + data.length;
    }
    const centralSize = central.reduce((n, x) => n + x.length, 0);
    const end = new Uint8Array([...u32(0x06054b50), ...u16(0), ...u16(0), ...u16(central.length), ...u16(central.length), ...u32(centralSize), ...u32(offset), ...u16(0)]);
    const blob = new Blob([...parts, ...central, end], { type: 'application/vnd.openxmlformats-officedocument.presentationml.presentation' });
    const url = URL.createObjectURL(blob); const a = document.createElement('a');
    a.href = url;
    a.download = reportFileName(M, 'pptx'); document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(url), 30000);
  } catch (e) { console.error('PowerPoint export failed', e); alert('Could not create PowerPoint: ' + e.message); }
}

// ── Report details dialog (customer, prepared by, logo) — shown before PDF/PowerPoint export ──
function reportDetailsDialog(kind) {
  return new Promise(resolve => {
    let saved = {}; try { saved = JSON.parse(localStorage.getItem('veeamscope.reportDetails') || '{}') || {}; } catch (e) {}
    let logo = saved.logo || null;
    const esc = v => String(v || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
    const wrap = document.createElement('div');
    wrap.id = 'vs-report-dialog';
    wrap.innerHTML = `<style>#vs-report-dialog{position:fixed;inset:0;background:rgba(10,25,35,.55);z-index:99999;display:flex;align-items:center;justify-content:center;font-family:'Segoe UI',Arial,sans-serif}
#vs-report-dialog .box{background:#fff;color:#203746;width:min(460px,calc(100vw - 32px));border-radius:10px;box-shadow:0 12px 40px rgba(0,0,0,.3);overflow:hidden}
#vs-report-dialog .hd{background:#102A3A;color:#fff;padding:16px 20px;font-weight:700;font-size:16px;border-left:5px solid #00A58A}
#vs-report-dialog .bd{padding:18px 20px;display:grid;gap:12px}
#vs-report-dialog label{font-size:12px;font-weight:600;color:#52616B;display:grid;gap:5px}
#vs-report-dialog input[type=text]{border:1px solid #CBD6DC;border-radius:6px;padding:8px 10px;font-size:14px;color:#203746}
#vs-report-dialog .lg{display:flex;align-items:center;gap:10px}#vs-report-dialog .lg img{max-height:36px;max-width:120px;border:1px solid #DDE5E9;border-radius:4px;padding:2px;background:#fff}
#vs-report-dialog .hint{font-size:11.5px;color:#6B7F8C}
#vs-report-dialog .ft{display:flex;justify-content:flex-end;gap:8px;padding:14px 20px;background:#F3F6F8}
#vs-report-dialog button{border:0;border-radius:6px;padding:9px 16px;font-size:14px;font-weight:600;cursor:pointer}
#vs-report-dialog .pri{background:#00A58A;color:#fff}#vs-report-dialog .sec2{background:#fff;color:#203746;border:1px solid #CBD6DC}#vs-report-dialog .lnk{background:none;color:#C62828;padding:4px 6px;font-size:12px}</style>
<div class="box" role="dialog" aria-modal="true" aria-labelledby="vs-rd-title"><div class="hd" id="vs-rd-title">${kind} report details</div><div class="bd">
<label>Customer name<input type="text" id="vs-rd-customer" maxlength="80" placeholder="e.g. Contoso Ltd" value="${esc(saved.customer)}"></label>
<label>Prepared by<input type="text" id="vs-rd-by" maxlength="80" placeholder="e.g. Your name, Company" value="${esc(saved.preparedBy)}"></label>
<label>Customer logo (PNG or JPEG, optional)<span class="lg"><input type="file" id="vs-rd-logo" accept="image/png,image/jpeg"><img id="vs-rd-prev" alt="" style="display:${logo ? 'block' : 'none'}" src="${logo ? logo.dataUrl : ''}"><button type="button" class="lnk" id="vs-rd-clear" style="display:${logo ? 'inline' : 'none'}">Remove</button></span></label>
<div class="hint">All fields are optional. Details are remembered in this browser for next time.</div></div>
<div class="ft"><button type="button" class="sec2" id="vs-rd-cancel">Cancel</button><button type="button" class="pri" id="vs-rd-ok">Create ${kind}</button></div></div>`;
    document.body.appendChild(wrap);
    const $ = id => wrap.querySelector('#' + id);
    const close = v => { wrap.remove(); document.removeEventListener('keydown', onKey); resolve(v); };
    const onKey = e => { if (e.key === 'Escape') close(null); };
    document.addEventListener('keydown', onKey);
    $('vs-rd-customer').focus();
    $('vs-rd-logo').addEventListener('change', e => {
      const f = e.target.files && e.target.files[0]; if (!f) return;
      if (!/^image\/(png|jpeg)$/.test(f.type)) { alert('Please choose a PNG or JPEG image.'); e.target.value = ''; return; }
      if (f.size > 2 * 1024 * 1024) { alert('Please choose an image smaller than 2 MB.'); e.target.value = ''; return; }
      const r = new FileReader();
      r.onload = () => { const img = new Image(); img.onload = () => { logo = { dataUrl: r.result, w: img.naturalWidth, h: img.naturalHeight }; $('vs-rd-prev').src = r.result; $('vs-rd-prev').style.display = 'block'; $('vs-rd-clear').style.display = 'inline'; }; img.src = r.result; };
      r.readAsDataURL(f);
    });
    $('vs-rd-clear').addEventListener('click', () => { logo = null; $('vs-rd-logo').value = ''; $('vs-rd-prev').style.display = 'none'; $('vs-rd-clear').style.display = 'none'; });
    $('vs-rd-cancel').addEventListener('click', () => close(null));
    $('vs-rd-ok').addEventListener('click', () => {
      const d = { customer: $('vs-rd-customer').value.trim(), preparedBy: $('vs-rd-by').value.trim(), logo };
      try { localStorage.setItem('veeamscope.reportDetails', JSON.stringify(d)); } catch (e) { try { localStorage.setItem('veeamscope.reportDetails', JSON.stringify({ customer: d.customer, preparedBy: d.preparedBy })); } catch (e2) {} }
      close(d);
    });
  });
}

function exportPowerPoint() {
  if (!Object.keys(DATA).length || !DATA.sessions) { alert('Please connect to VBR and load the dashboard data before exporting.'); return; }
  reportDetailsDialog('PowerPoint').then(d => { if (d) exportPowerPointWith(d); });
}

function printReport() {
  if (!Object.keys(DATA).length || !DATA.sessions) { alert('Please connect to VBR first.'); return; }
  reportDetailsDialog('PDF').then(d => { if (d) printReportWith(d); });
}

// ── PDF / print report ──────────────────────────────────────────────────────
function printReportWith(details = {}) {
  if (!Object.keys(DATA).length || !DATA.sessions) { alert('Please connect to VBR first.'); return; }
  let M; try { M = buildHealthModel(details); } catch (e) { console.error(e); alert('Could not build the report: ' + e.message); return; }
  const h = v => escapeHtml(v === null || v === undefined || v === '' ? '—' : v);
  const cell = c => (c && typeof c === 'object' && 'v' in c) ? `<span class="t-${c.tone}">${h(c.v)}</span>` : h(c);
  const sevCls = s => s === 'High' ? 'bad' : s === 'Medium' ? 'warn' : 'info';
  const tilesHtml = list => `<div class="tiles">${list.map(t => `<div class="tile ${t.tone ? 'tn-' + t.tone : ''}"><div class="tl">${h(t.label)}</div><div class="tv">${h(t.value)}</div>${t.sub ? `<div class="ts">${h(t.sub)}</div>` : ''}</div>`).join('')}</div>`;
  const tableHtml = b => `<div class="blk"><h3>${h(b.title)}</h3><table class="grid"><colgroup>${b.columns.map(c => `<col style="width:${(c.w / b.columns.reduce((n, x) => n + x.w, 0) * 100).toFixed(1)}%">`).join('')}</colgroup><thead><tr>${b.columns.map(c => `<th class="${c.a === 'r' ? 'r' : c.a === 'c' ? 'c' : ''}">${h(c.h)}</th>`).join('')}</tr></thead><tbody>${b.rows.length ? b.rows.map(r => `<tr>${b.columns.map((c, i) => `<td class="${c.a === 'r' ? 'r' : c.a === 'c' ? 'c' : ''}">${cell(r[i])}</td>`).join('')}</tr>`).join('') : `<tr><td colspan="${b.columns.length}" class="empty">${h(b.empty || 'None')}</td></tr>`}</tbody></table></div>`;
  const kvHtml = kvs => `<div class="kvwrap">${kvs.map(b => `<div class="kv"><h3>${h(b.title)}</h3><table class="kvt">${b.rows.map(r => `<tr><th>${h(r[0])}</th><td>${cell(r[1])}</td></tr>`).join('')}</table></div>`).join('')}</div>`;
  const chartHtml = b => {
    const n = b.days.length, max = Math.max(1, ...b.days.map(d => d.ok + d.warn + d.fail));
    const Wd = 700, Hd = 150, px = 34, pb = 20, plotW = Wd - px, plotH = Hd - pb - 6, step = plotW / n, bw = step * 0.66;
    let bars = '';
    b.days.forEach((d, i) => {
      let top = 6 + plotH; const x = px + i * step + (step - bw) / 2;
      [['ok', '#1E8E5A'], ['warn', '#C77700'], ['fail', '#C62828']].forEach(([k, c]) => { const v = d[k]; if (!v) return; const hh = Math.max(1.2, plotH * v / max); top -= hh; bars += `<rect x="${x.toFixed(1)}" y="${top.toFixed(1)}" width="${bw.toFixed(1)}" height="${hh.toFixed(1)}" fill="${c}"><title>${h(reportDate(d.date))}: ${d.ok} success, ${d.warn} warning, ${d.fail} failed</title></rect>`; });
      if (i % 5 === 0 || i === n - 1) bars += `<text x="${(px + i * step + step / 2).toFixed(1)}" y="${Hd - 5}" text-anchor="middle">${h(reportDate(d.date).slice(0, 6))}</text>`;
    });
    return `<div class="blk chart"><h3>${h(b.title)}<span class="legend"><i style="background:#1E8E5A"></i>Success<i style="background:#C77700"></i>Warning<i style="background:#C62828"></i>Failed</span></h3><svg viewBox="0 0 ${Wd} ${Hd}" role="img" aria-label="${h(b.title)}"><line x1="${px}" x2="${Wd}" y1="6" y2="6" class="g"/><line x1="${px}" x2="${Wd}" y1="${(6 + plotH / 2).toFixed(1)}" y2="${(6 + plotH / 2).toFixed(1)}" class="g"/><line x1="${px}" x2="${Wd}" y1="${6 + plotH}" y2="${6 + plotH}" class="b"/><text x="${px - 6}" y="10" text-anchor="end">${max}</text><text x="${px - 6}" y="${(10 + plotH / 2).toFixed(1)}" text-anchor="end">${Math.round(max / 2)}</text>${bars}</svg></div>`;
  };
  const sectionHtml = (s, n) => `<section class="sec" id="${s.id}"><div class="sh"><span class="sn">${String(n).padStart(2, '0')}</span><h2>${h(s.title)}</h2>${s.subtitle ? `<span class="ssub">${h(s.subtitle)}</span>` : ''}</div>${s.tiles?.length ? tilesHtml(s.tiles) : ''}${s.blocks.some(b => b.type === 'kv') ? kvHtml(s.blocks.filter(b => b.type === 'kv')) : ''}${s.blocks.filter(b => b.type !== 'kv').map(b => b.type === 'note' ? `<p class="note">${h(b.text)}</p>` : b.type === 'chart' ? chartHtml(b) : tableHtml(b)).join('')}</section>`;
  const toc = ['Executive Summary', 'Findings & Action Plan', ...M.sections.map(s => s.title), 'Scope & Method'];

  const css = `
  @page{size:A4 portrait;margin:0}
  *{box-sizing:border-box;margin:0;padding:0}
  html{-webkit-print-color-adjust:exact;print-color-adjust:exact}
  body{font-family:'Segoe UI','Inter',Arial,sans-serif;font-size:9.5pt;line-height:1.4;color:#203746;background:#fff}
  :root{--navy:#102A3A;--teal:#00A58A;--muted:#6B7F8C;--line:#DDE5E9;--bg:#F3F6F8;--good:#1E8E5A;--warn:#C77700;--bad:#C62828;--info:#2F6F9F}
  .t-good{color:var(--good);font-weight:600}.t-warn{color:var(--warn);font-weight:600}.t-bad{color:var(--bad);font-weight:600}.t-muted{color:var(--muted)}.t-info{color:var(--info);font-weight:600}
  /* Cover */
  .cover{width:210mm;height:296mm;background:var(--navy);color:#fff;position:relative;overflow:hidden;break-after:page;page-break-after:always;padding:30mm 22mm 20mm 26mm;display:flex;flex-direction:column}
  .cover:before{content:'';position:absolute;left:0;top:0;bottom:0;width:5mm;background:var(--teal)}
  .brand{display:flex;align-items:center;gap:8px;font-size:13pt;font-weight:700;color:#7FD3C3;letter-spacing:.3px}
  .brand svg{width:26px;height:26px}
  .kick{margin-top:38mm;font-size:8.5pt;letter-spacing:2px;color:#8FB8C4;font-weight:700}
  .ct{font-size:30pt;font-weight:800;line-height:1.12;margin-top:4mm}
  .cbar{width:22mm;height:1.6mm;background:var(--teal);margin:9mm 0}
  .cmeta{display:grid;grid-template-columns:1fr 1fr;gap:6mm 10mm;max-width:150mm}
  .cmeta div span{display:block;font-size:7.5pt;letter-spacing:1.5px;color:#8FB8C4;font-weight:700;margin-bottom:1mm}
  .cmeta div b{font-size:12pt;font-weight:600}
  .cstat{margin-top:auto;display:flex;gap:5mm;align-items:stretch}
  .pill{padding:4mm 6mm;border-radius:2mm;font-weight:800;font-size:12pt;display:flex;align-items:center}
  .pill.good{background:var(--good)}.pill.warn{background:var(--warn)}.pill.bad{background:var(--bad)}
  .sevbox{background:#173B4B;border-left:1.2mm solid;padding:2.5mm 5mm;min-width:30mm}.sevbox b{font-size:18pt;display:block}.sevbox span{font-size:7.5pt;color:#B7C8D0}
  .sevbox.bad{border-color:var(--bad)}.sevbox.warn{border-color:var(--warn)}.sevbox.info{border-color:var(--info)}
  .score{background:#173B4B;border-radius:2mm;padding:2.5mm 5mm;display:flex;flex-direction:column;justify-content:center;min-width:40mm;white-space:nowrap}.score span{font-size:7.5pt;letter-spacing:1.5px;color:#8FB8C4;font-weight:700}.score b{font-size:24pt;line-height:1.1}.score b small{font-size:10pt;color:#B7C8D0;font-weight:600}
  .score.good b{color:#4ADE9F}.score.warn b{color:#FFC163}.score.bad b{color:#FF7A7A}
  .risk{margin-top:6mm;background:#173B4B;border-left:1.2mm solid var(--bad);padding:3mm 5mm;max-width:175mm}.risk span{display:block;font-size:7.5pt;letter-spacing:1.5px;color:#8FB8C4;font-weight:700;margin-bottom:1mm}.risk b{font-size:10.5pt;font-weight:600;line-height:1.35}
  .ro-note{margin-top:4mm;font-size:8pt;color:#B7C8D0}.ro-note b{color:#fff}
  .cfoot{margin-top:10mm;font-size:7.5pt;color:#8FB8C4;letter-spacing:1px;display:flex;justify-content:space-between}
  /* Page frame: thead/tfoot repeat on every printed page to provide margins and a running header */
  table.frame{width:100%;border-collapse:collapse}
  table.frame>thead>tr>td{height:20mm;vertical-align:bottom;padding:0 16mm 4mm}
  table.frame>tfoot>tr>td{height:14mm;vertical-align:top;padding:3mm 16mm 0}
  table.frame>tbody>tr>td{padding:0 16mm}
  .rh{display:flex;justify-content:space-between;border-bottom:.3mm solid var(--line);padding-bottom:2mm;font-size:7.5pt;color:var(--muted)}
  .rh b{color:var(--navy)}
  .rf{display:flex;justify-content:space-between;border-top:.3mm solid var(--line);padding-top:2mm;font-size:7pt;color:var(--muted)}
  /* Content */
  .sec{margin-top:7mm}
  .sec.first{margin-top:0}
  .newpage{break-before:page;page-break-before:always}
  .sh{display:flex;align-items:baseline;gap:3mm;border-bottom:.6mm solid var(--navy);padding-bottom:1.6mm;margin-bottom:4mm;break-after:avoid;page-break-after:avoid}
  .sn{font-size:9pt;font-weight:800;color:var(--teal)}
  h2{font-size:15pt;font-weight:800;color:var(--navy)}
  .ssub{margin-left:auto;font-size:8pt;color:var(--muted)}
  h3{font-size:10pt;font-weight:700;color:var(--navy);margin:4mm 0 1.8mm;break-after:avoid;page-break-after:avoid}
  .tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(36mm,1fr));gap:2.5mm;margin-bottom:2mm;break-inside:avoid}
  .tile{border:.3mm solid var(--line);border-top:1mm solid var(--teal);border-radius:1mm;padding:2.5mm 3mm;background:#fff}
  .tile.tn-good{border-top-color:var(--good)}.tile.tn-warn{border-top-color:var(--warn)}.tile.tn-bad{border-top-color:var(--bad)}
  .tl{font-size:6.8pt;letter-spacing:.8px;text-transform:uppercase;color:var(--muted);font-weight:700}
  .tv{font-size:15pt;font-weight:800;color:var(--navy);margin-top:.8mm;line-height:1.1}
  .tn-good .tv{color:var(--good)}.tn-warn .tv{color:var(--warn)}.tn-bad .tv{color:var(--bad)}
  .ts{font-size:7pt;color:var(--muted);margin-top:.8mm}
  .kpis{grid-template-columns:repeat(4,1fr)}
  table.grid{width:100%;border-collapse:collapse;table-layout:fixed;font-size:8.3pt}
  table.grid thead{display:table-header-group}
  table.grid th{background:#1D3A4A;color:#fff;text-align:left;font-weight:600;font-size:6.8pt;letter-spacing:.1px;text-transform:uppercase;padding:1.8mm 1.5mm;overflow-wrap:normal;word-break:keep-all;hyphens:none;vertical-align:bottom}
  table.grid td{padding:1.6mm 1.5mm;border-bottom:.25mm solid var(--line);vertical-align:top;overflow-wrap:break-word;word-break:normal;hyphens:manual}
  table.grid tbody tr:nth-child(even) td{background:#F7FAFB}
  table.grid tr{break-inside:avoid;page-break-inside:avoid}
  .r{text-align:right}.c{text-align:center}
  td.empty{color:var(--muted);font-style:italic}
  .kvwrap{display:grid;grid-template-columns:1fr 1fr;gap:6mm;break-inside:avoid}
  table.kvt{width:100%;border-collapse:collapse;font-size:8.6pt}
  table.kvt th{width:42%;text-align:left;font-weight:500;color:var(--muted);padding:1.5mm 2mm;border-bottom:.25mm solid var(--line)}
  table.kvt td{font-weight:600;padding:1.5mm 2mm;border-bottom:.25mm solid var(--line);overflow-wrap:break-word}
  .note{font-size:7.8pt;color:var(--muted);margin-top:2mm}
  .sev{display:inline-block;min-width:15mm;text-align:center;color:#fff;font-weight:700;font-size:7pt;letter-spacing:.5px;padding:.6mm 1.5mm;border-radius:.8mm;text-transform:uppercase}
  .sev.bad{background:var(--bad)}.sev.warn{background:var(--warn)}.sev.info{background:var(--info)}
  .finding b{display:block;color:var(--navy)}
  .finding span{color:#4A5E6A}
  .ok{color:var(--good);font-weight:700}
  .summary-line{font-size:10pt;margin:0 0 4mm;color:#30495A}
  .toc{columns:2;column-gap:10mm;font-size:8.5pt;margin-top:3mm}
  .toc div{display:flex;gap:2mm;padding:1.2mm 0;border-bottom:.25mm dotted var(--line);break-inside:avoid}
  .toc div span{color:var(--teal);font-weight:800;width:6mm}
  .scope li{margin:0 0 1.5mm 4mm;font-size:8.6pt}
  #scope{break-inside:avoid;page-break-inside:avoid}
  .chart{break-inside:avoid}.chart svg{width:100%;height:auto;display:block;font-size:8px;fill:#6B7F8C}.chart line.g{stroke:#DDE5E9;stroke-width:.6}.chart line.b{stroke:#6B7F8C;stroke-width:.8}
  .legend{float:right;font-size:7.5pt;font-weight:500;color:var(--muted)}.legend i{display:inline-block;width:2.4mm;height:2.4mm;margin:0 1.2mm 0 4mm;vertical-align:-.2mm}
  .clogo{position:absolute;top:26mm;right:22mm;background:#fff;border-radius:2mm;padding:3mm 4mm;max-width:62mm;max-height:26mm;display:flex;align-items:center;justify-content:center}.clogo img{max-width:54mm;max-height:20mm;display:block}
  table.grid td.blank{height:8mm}
  .passed{columns:2;column-gap:8mm;font-size:8.5pt;line-height:1.55}.passed div{break-inside:avoid}.passed .muted{color:var(--muted);font-size:7.5pt}
  td .area{display:block;font-size:7pt;color:var(--muted);margin-top:1mm}
  @media screen{body{background:#E9EEF1}.cover,table.frame{max-width:210mm;margin:0 auto 6mm;box-shadow:0 2px 12px rgba(0,0,0,.12)}table.frame{background:#fff}}
  `;
  const logo = `<svg viewBox="0 0 48 48" aria-hidden="true"><rect x="2" y="2" width="44" height="44" rx="11" fill="#00A58A"/><path d="M24 11.5 33 15v7.2c0 6.1-3.6 10.5-9 13.1-5.4-2.6-9-7-9-13.1V15l9-3.5Z" fill="none" stroke="#fff" stroke-width="2.8" stroke-linejoin="round"/><path d="m19.7 23.8 3 3 5.8-6" fill="none" stroke="#fff" stroke-width="2.8" stroke-linecap="round" stroke-linejoin="round"/></svg>`;
  const findingsTable = M.findings.length ? `<table class="grid"><colgroup><col style="width:4%"><col style="width:10%"><col style="width:33%"><col style="width:29%"><col style="width:10%"><col style="width:7%"><col style="width:7%"></colgroup><thead><tr><th class="c">#</th><th>Priority</th><th>Finding</th><th>Recommended action</th><th>Owner</th><th>Due</th><th>Status</th></tr></thead><tbody>${M.findings.map((f, i) => `<tr><td class="c">${i + 1}</td><td><span class="sev ${sevCls(f.sev)}">${h(f.sev)}</span><span class="area">${h(f.area)}</span></td><td class="finding"><b>${h(f.title)}</b><span>${h(f.detail)}</span></td><td>${h(f.rec)}</td><td class="blank"></td><td class="blank"></td><td class="blank"></td></tr>`).join('')}</tbody></table>` : `<p class="ok">✓ No issues were detected by the automated checks.</p>`;
  const passedTable = M.passed.length ? `<div class="blk"><h3>Checks passed (${M.passed.length})</h3><div class="passed">${M.passed.map(c => `<div><span class="ok">✓</span> ${h(c.title)} <span class="muted">· ${h(c.area)}</span></div>`).join('')}</div></div>` : '';

  const html = `<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><title>${h(reportFileName(M, 'pdf').replace(/\.pdf$/, ''))}</title><style>${css}</style></head><body>
<section class="cover">
  <div class="brand">${logo}<span>VeeamScope</span></div>
  ${M.meta.logo && M.meta.logo.dataUrl ? `<div class="clogo"><img src="${M.meta.logo.dataUrl}" alt="Customer logo"></div>` : ''}
  <div class="kick">BACKUP INFRASTRUCTURE ASSESSMENT</div>
  <div class="ct">Veeam Backup &amp; Replication<br>Health Check Report</div>
  <div class="cbar"></div>
  <div class="cmeta">
    ${M.meta.customer ? `<div><span>PREPARED FOR</span><b>${h(M.meta.customer)}</b></div>` : ''}
    ${M.meta.preparedBy ? `<div><span>PREPARED BY</span><b>${h(M.meta.preparedBy)}</b></div>` : ''}
    <div><span>BACKUP SERVER</span><b>${h(M.meta.server)}</b></div>
    <div><span>VBR VERSION</span><b>${h(M.meta.version)}</b></div>
    <div><span>OPERATING SYSTEM</span><b>${h(M.meta.os)}</b></div>
    <div><span>EDITION</span><b>${h(M.meta.edition)}</b></div>
    <div><span>GENERATED</span><b>${h(M.meta.generated)}</b></div>
    <div><span>REPORT TOOL</span><b>${h(M.meta.tool)}</b></div>
  </div>
  <div class="cstat">
    <div class="score ${M.scoreTone}"><span>HEALTH SCORE</span><b>${M.healthScore}<small> / 100</small></b></div>
    <div class="pill ${M.overall.tone}">${h(M.overall.label)}</div>
    <div class="sevbox bad"><b>${M.sevCount.High}</b><span>High priority</span></div>
    <div class="sevbox warn"><b>${M.sevCount.Medium}</b><span>Medium priority</span></div>
    <div class="sevbox info"><b>${M.sevCount.Low}</b><span>Low priority</span></div>
  </div>
  ${M.biggestRisk ? `<div class="risk"><span>BIGGEST RISK</span><b>${h(M.biggestRisk.title)} — ${h(M.biggestRisk.detail)}</b></div>` : ''}
  <div class="ro-note"><b>Read only:</b> collected through the VBR REST API only. No changes were made to the backup server and no credentials were stored.</div>
  <div class="cfoot"><span>CONFIDENTIAL</span><span>Prepared with VeeamScope · Developed by Moro Hekim</span></div>
</section>
<table class="frame">
<thead><tr><td><div class="rh"><span><b>Veeam Health Check</b> · ${M.meta.customer ? h(M.meta.customer) + ' · ' : ''}${h(M.meta.server)}</span><span>${h(M.meta.generated)}</span></div></td></tr></thead>
<tfoot><tr><td><div class="rf"><span>${h(M.meta.tool)} · Confidential</span><span>Read-only · Generated from VBR REST API data</span></div></td></tr></tfoot>
<tbody><tr><td>
<section class="sec first" id="summary">
  <div class="sh"><span class="sn">01</span><h2>Executive Summary</h2><span class="ssub">${h(M.meta.server)} · VBR ${h(M.meta.version)}</span></div>
  <p class="summary-line">Health score: <span class="t-${M.scoreTone}">${M.healthScore} / 100</span> · Overall status: <span class="t-${M.overall.tone}">${h(M.overall.label)}</span> — ${M.findings.length ? `${M.findings.length} finding(s) need attention (${M.sevCount.High} high, ${M.sevCount.Medium} medium, ${M.sevCount.Low} low) and ${M.passed.length} check(s) passed.` : `all ${M.passed.length} automated checks passed.`} <span class="muted">The health score is the share of automated checks passed, weighted by priority (high 3, medium 2, low 1); any open high-priority finding caps it at 74.</span></p>
  ${tilesHtml(M.kpis).replace('class="tiles"', 'class="tiles kpis"')}
  <h3>Contents</h3><div class="toc">${toc.map((t, i) => `<div><span>${String(i + 1).padStart(2, '0')}</span>${h(t)}</div>`).join('')}</div>
</section>
<section class="sec" id="findings">
  <div class="sh"><span class="sn">02</span><h2>Findings &amp; Action Plan</h2><span class="ssub">${M.sevCount.High} high · ${M.sevCount.Medium} medium · ${M.sevCount.Low} low — agree owner, due date and status with the customer</span></div>
  ${findingsTable}
  ${passedTable}
</section>
${M.sections.map((s, i) => sectionHtml(s, i + 3)).join('')}
<section class="sec" id="scope">
  <div class="sh"><span class="sn">${String(M.sections.length + 3).padStart(2, '0')}</span><h2>Scope &amp; Method</h2></div>
  <ul class="scope">${M.coverage.map(c => `<li>${h(c)}</li>`).join('')}</ul>
</section>
</td></tr></tbody></table>
</body></html>`;

  savePdfReport(html, reportFileName(M, 'pdf'));
}

// Saves the report straight to a PDF file. The local PowerShell server renders the HTML with
// Microsoft Edge or Google Chrome in headless mode, so the file gets the same name pattern as the
// PowerPoint export. Fallback (offline snapshot, no Edge/Chrome): the browser print dialog, with the
// file name pre-filled from the document title.
async function savePdfReport(html, fileName) {
  const toast = document.createElement('div');
  toast.className = 'vs-toast';
  toast.textContent = 'Creating PDF…';
  toast.style.cssText = 'position:fixed;right:20px;bottom:20px;z-index:10000;background:#1f2937;color:#fff;padding:10px 16px;border-radius:8px;font:600 12px Inter,Segoe UI,sans-serif;box-shadow:0 6px 24px rgba(0,0,0,.3)';
  document.body.appendChild(toast);
  try {
    if (window.__VEEAMSCOPE_EXPORT_DATA__ || !/^https?:$/.test(location.protocol)) throw new Error('offline');
    const ctl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctl ? setTimeout(() => ctl.abort(), 120000) : null;
    let r;
    try {
      r = await fetch('/api/pdf', { method: 'POST', headers: { 'Content-Type': 'text/html; charset=utf-8', 'X-VeeamScope': '1' }, body: html, signal: ctl ? ctl.signal : undefined });
    } finally { if (timer) clearTimeout(timer); }
    const type = r.headers.get('Content-Type') || '';
    if (!r.ok || !/pdf/i.test(type)) { let msg = 'HTTP ' + r.status; try { msg = (await r.json()).error || msg; } catch (e) { } throw new Error(msg); }
    const blob = await r.blob();
    const url = URL.createObjectURL(blob), a = document.createElement('a');
    a.href = url; a.download = fileName; document.body.appendChild(a); a.click(); a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 30000);
    toast.textContent = 'PDF saved: ' + fileName;
    setTimeout(() => toast.remove(), 4000);
  } catch (e) {
    toast.remove();
    if (e && e.message && e.message !== 'offline') console.warn('Direct PDF save not available, opening the print dialog instead:', e.message);
    printHtmlFallback(html);
  }
}
function printHtmlFallback(html) {
  const frame = document.createElement('iframe');
  frame.setAttribute('aria-hidden', 'true');
  frame.style.cssText = 'position:fixed;right:0;bottom:0;width:0;height:0;border:0;visibility:hidden';
  document.body.appendChild(frame);
  const doc = frame.contentWindow.document;
  doc.open(); doc.write(html); doc.close();
  // Chrome and Edge propose the top document's title as the PDF file name.
  const oldTitle = document.title, newTitle = doc.title;
  const go = () => {
    try { document.title = newTitle; frame.contentWindow.focus(); frame.contentWindow.print(); } catch (e) { alert('Could not open the print dialog: ' + e.message); }
    setTimeout(() => { document.title = oldTitle; frame.remove(); }, 1500);
  };
  try { (doc.fonts && doc.fonts.ready ? doc.fonts.ready : Promise.resolve()).then(() => setTimeout(go, 300)); } catch (e) { setTimeout(go, 600); }
}
</script>
</body>
</html>
'@

# ── Headless browser for direct PDF save (Edge first, then Chrome/Chromium) ──
function Find-PdfBrowser {
    $candidates = @()
    foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:LOCALAPPDATA)) {
        if (-not $base) { continue }
        $candidates += (Join-Path $base 'Microsoft\Edge\Application\msedge.exe')
    }
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if (-not $base) { continue }
        $candidates += (Join-Path $base 'Google\Chrome\Application\chrome.exe')
    }
    foreach ($exe in @('msedge.exe', 'chrome.exe')) {
        foreach ($hive in @('HKLM:', 'HKCU:')) {
            try {
                $v = (Get-ItemProperty -Path "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe" -ErrorAction Stop).'(default)'
                if ($v) { $candidates += $v.Trim('"') }
            } catch { }
        }
    }
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    foreach ($name in @('msedge', 'microsoft-edge', 'google-chrome', 'chromium', 'chromium-browser')) {
        $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
    }
    return $null
}

# ── HTTP Listener / Proxy ────────────────────────────────────────────────────
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$ListenPort/")
try {
    $listener.Start()
} catch {
    Write-Host ""
    Write-Host "  Could not start the local web server on port $ListenPort." -ForegroundColor Red
    Write-Host "  $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "  If another program (or another VeeamScope window) uses this port, close it or run:" -ForegroundColor Yellow
    Write-Host "      .\$(Split-Path -Leaf $PSCommandPath) -ListenPort 8089" -ForegroundColor Yellow
    Write-Host ""
    return
}

Write-Host ""
Write-Host "  ╔══════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "  ║   Veeam Health Check — REST API Dashboard   ║" -ForegroundColor Cyan
Write-Host "  ╠══════════════════════════════════════════════╣" -ForegroundColor Cyan
Write-Host ("  ║  Open:  {0,-37}║" -f "http://localhost:$ListenPort") -ForegroundColor Green
Write-Host "  ║  Stop:  Press Ctrl+C in this window         ║" -ForegroundColor Yellow
Write-Host "  ╚══════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""

# Auto-open browser
Start-Process "http://localhost:$ListenPort"


function Invoke-VbrApiPost {
    param($BaseUrl, $Token, $Path, $Body)
    try {
        $bodyJson = if ($null -ne $Body) { ConvertTo-Json -InputObject $Body -Depth 20 -Compress } else { '' }
        $json = [VbrHttp]::PostApi("$BaseUrl$Path", $bodyJson, $Token, $script:ApiVersion)
        $obj = $json | ConvertFrom-Json
        if ($obj -and $obj.PSObject.Properties['errorCode']) {
            return @{ _error = "$($obj.errorCode): $($obj.message)" }
        }
        return $obj
    } catch {
        return @{ _error = $_.Exception.Message }
    }
}

function Get-VbrUnstructuredShareStats {
    param([string]$BaseUrl, [string]$Token, $Share)

    $stat = [ordered]@{
        id = [string]$Share.id
        name = [string]$Share.name
        path = [string]$Share.path
        type = [string]$Share.type
        totalSizeBytes = [long]0
        filesCount = [long]0
        foldersCount = [long]0
        browseStatus = 'Unable to Check'
        error = $null
    }

    $browse = $null
    try {
        $browse = Invoke-VbrApiPost -BaseUrl $BaseUrl -Token $Token `
            -Path "/api/v1/inventory/unstructuredDataServers/$($Share.id)/startBrowse?timeout=10" -Body $null
        if ($browse -is [hashtable] -and $browse.ContainsKey('_error')) { throw $browse._error }
        if (-not $browse.sessionId -or -not $browse.rootPath) {
            throw 'startBrowse response did not contain sessionId/rootPath.'
        }

        $sessionId = [string]$browse.sessionId
        $visited = New-Object 'System.Collections.Generic.HashSet[string]'
        $pageSize = 200

        function Visit-VbrShareFolder {
            param([string]$FolderPath, [int]$Depth)
            if ($Depth -gt 64) { return }
            if (-not $visited.Add($FolderPath.ToLowerInvariant())) { return }

            $skip = 0
            $total = $null
            do {
                $body = @{
                    path = $FolderPath
                    pagination = @{ skip = $skip; limit = $pageSize }
                }
                $page = Invoke-VbrApiPost -BaseUrl $BaseUrl -Token $Token `
                    -Path "/api/v1/inventory/unstructuredDataServers/sessions/$sessionId/browse" -Body $body
                if ($page -is [hashtable] -and $page.ContainsKey('_error')) { throw $page._error }

                $entries = @($page.items)
                foreach ($entry in $entries) {
                    $itemType = [string]$entry.itemType
                    if (-not $itemType) { $itemType = [string]$entry.type }

                    if ($itemType -ieq 'File') {
                        $stat.filesCount++
                        if ($null -ne $entry.size) { $stat.totalSizeBytes += [long]$entry.size }
                    }
                    elseif ($itemType -ieq 'Folder') {
                        $stat.foldersCount++
                        if ($entry.fullName) {
                            Visit-VbrShareFolder -FolderPath ([string]$entry.fullName) -Depth ($Depth + 1)
                        }
                    }
                }

                if ($null -eq $total) {
                    $total = if ($page.pagination -and $null -ne $page.pagination.total) {
                        [int]$page.pagination.total
                    } else { $entries.Count }
                }
                $skip += $entries.Count
                if ($entries.Count -eq 0) { break }
            } while ($skip -lt $total)
        }

        Visit-VbrShareFolder -FolderPath ([string]$browse.rootPath) -Depth 0
        $stat.browseStatus = 'Success'
    }
    catch {
        $stat.error = $_.Exception.Message
        $stat.browseStatus = 'Unable to Check'
        $stat.totalSizeBytes = $null
        $stat.filesCount = $null
        $stat.foldersCount = $null
    }
    finally {
        if ($browse -and $browse.sessionId) {
            try {
                $null = Invoke-VbrApiPost -BaseUrl $BaseUrl -Token $Token `
                    -Path "/api/v1/inventory/unstructuredDataServers/sessions/$($browse.sessionId)/stop" -Body $null
            } catch { }
        }
    }
    return [PSCustomObject]$stat
}

function Invoke-VbrApi {
    param($BaseUrl, $Token, $Path)
    try {
        $json = [VbrHttp]::Get("$BaseUrl$Path", $Token, $script:ApiVersion)
        $obj = $json | ConvertFrom-Json
        if ($obj -and $obj.PSObject.Properties['errorCode']) {
            return @{ _error = "$($obj.errorCode): $($obj.message)" }
        }
        return $obj
    } catch {
        return @{ _error = $_.Exception.Message }
    }
}

while ($listener.IsListening) {
    try { $ctx = $listener.GetContext() } catch { break }
    $req  = $ctx.Request
    $resp = $ctx.Response
    try {

    $path = $req.Url.LocalPath

    # ── Serve dashboard HTML ────────────────────────────────────────────────
    if ($path -eq '/' -or $path -eq '/index.html') {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($HTML)
        $resp.ContentType     = 'text/html; charset=utf-8'
        $resp.ContentLength64 = $bytes.Length
        $resp.OutputStream.Write($bytes, 0, $bytes.Length)
        $resp.OutputStream.Close()
        continue
    }

    # ── Proxy API connect call ──────────────────────────────────────────────
    if ($path -eq '/api/connect' -and $req.HttpMethod -eq 'POST') {
        try {
            $body = New-Object System.IO.StreamReader($req.InputStream)
            $json = $body.ReadToEnd() | ConvertFrom-Json

            $host2 = $json.host
            $port2 = $json.port
            $user2 = $json.user
            $pass2 = $json.pass

            $baseUrl = "https://${host2}:${port2}"

            # Auth
            $authBody = "grant_type=password&username=$([Uri]::EscapeDataString($user2))&password=$([Uri]::EscapeDataString($pass2))"
            $authJson = [VbrHttp]::Post("$baseUrl/api/oauth2/token", $authBody, "application/x-www-form-urlencoded", $script:ApiVersion)
            $authResp = $authJson | ConvertFrom-Json
            if (-not $authResp.access_token) { throw "Auth failed: $authJson" }
            $token = $authResp.access_token

            $script:vbrToken   = $token
            $script:vbrBaseUrl = $baseUrl
            $script:vbrUser    = $user2
            $script:vbrPass    = $pass2
            Write-Host "  [OK] Authenticated to ${host2}:${port2} as $user2" -ForegroundColor Green

            # Fetch all endpoints
            $endpoints = @{
                license      = '/api/v1/license'
                licenseInstances = '/api/v1/license/instances?limit=200'
                licenseCapacity  = '/api/v1/license/capacity'
                licenseSockets   = '/api/v1/license/sockets?limit=200'
                serverInfo   = '/api/v1/serverInfo'
                serverTime   = '/api/v1/serverTime'
                configBackup = '/api/v1/configBackup'
                proxies      = '/api/v1/backupInfrastructure/proxies?limit=200'
                repos        = '/api/v1/backupInfrastructure/repositories?limit=200&excludeExtents=false'
                sobr         = '/api/v1/backupInfrastructure/scaleOutRepositories?limit=200'
                managed      = '/api/v1/backupInfrastructure/managedServers?limit=200'
                sessions     = '/api/v1/sessions?limit=500&orderAsc=false'
                malware          = '/api/v1/malwareDetection/events?limit=200'
                backupObjects    = '/api/v1/backupObjects?limit=200'
                repoStates       = '/api/v1/backupInfrastructure/repositories/states?limit=200'
                taskSessions     = '/api/v1/taskSessions?limit=200&orderAsc=false'
                jobStates             = '/api/v1/jobs/states?limit=200'
                trafficRules          = '/api/v1/trafficRules'
                inventoryVmware       = '/api/v1/inventory/vmware/hosts'
                inventoryUnstructured = '/api/v1/inventory/unstructuredDataServers'
                inventoryEntra        = '/api/v1/inventory/entraId/tenants'
                # ── Additional REST-only inventory and configuration endpoints ──
                backups               = '/api/v1/backups?limit=200'
                restorePoints         = '/api/v1/restorePoints?limit=200&orderAsc=false'
                replicas              = '/api/v1/replicas?limit=200'
                credentials           = '/api/v1/credentials?limit=200'
                cloudCredentials      = '/api/v1/cloudCredentials?limit=200'
                encryptionPasswords   = '/api/v1/encryptionPasswords?limit=200'
                globalExclusions      = '/api/v1/globalExclusions/vm?limit=200'
                generalOptions        = '/api/v1/generalOptions'
                emailSettings         = '/api/v1/generalOptions/emailSettings'
                notifications         = '/api/v1/generalOptions/notifications'
                eventForwarding       = '/api/v1/generalOptions/eventForwarding'
                jobInventory          = '/api/v1/jobs?limit=200'
                # ── Malware Detection endpoints verified against VBR REST API 1.3-rev2 documentation ──
                malwareFileMasks      = '/api/v1/malwareDetection/settings/fileDetection/suspiciousFileMasks'
                malwareTrustedExt     = '/api/v1/malwareDetection/settings/fileDetection/allowedTrustedExtensions'
                malwareIoc            = '/api/v1/malwareDetection/settings/fileDetection/indicatorsOfCompromise'
                malwareYara           = '/api/v1/malwareDetection/yaraRules'
                malwareObjects        = '/api/v1/malwareDetection/backupObjects'
                securityUsers        = '/api/v1/security/users?limit=200'
                securitySettings     = '/api/v1/security/settings'
                mfa                   = '/api/v1/security/settings'
                malwareSettings       = '/api/v1/malwareDetection/settings/general'
                securityAnalyzer      = '/api/v1/securityAnalyzer/bestPractices'
                securityLastRun       = '/api/v1/securityAnalyzer/lastRun'
                # ── Health-check additions (VBR REST API 1.3-rev2, read-only GET operations) ──
                serverCertificate     = '/api/v1/serverCertificate'
                mountServers          = '/api/v1/backupInfrastructure/mountServers?limit=200'
                agentProtectionGroups = '/api/v1/agents/protectionGroups?limit=200'
                agentEntities         = '/api/v1/agents/discoveredEntities?limit=1000'
            }

            # Endpoints whose path differs between revisions: used only if the primary path above fails
            $fallbackEndpoints = @{
                inventoryUnstructured = '/api/v1/inventory/unstructureddata'
                inventoryEntra        = '/api/v1/inventory/entra'
            }

            $result = @{}
            foreach ($k in $endpoints.Keys) {
                Write-Host "  [..] Fetching $k" -ForegroundColor DarkGray
                $result[$k] = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $endpoints[$k]
            }

            # Linux Software Appliance HA inventory. Windows VBR deliberately skips this request.
            # Read-only operation: Get High Availability Cluster (VBR REST API 1.3-rev2).
            if ($result['serverInfo'] -and $result['serverInfo'].platform -eq 'Linux') {
                Write-Host "  [..] Fetching Linux appliance HA cluster" -ForegroundColor DarkGray
                $haResponse = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path '/api/v1/highAvailabilityCluster'
                $result['haCluster'] = $haResponse
            }

            # Restore point age (RPO): page through the newest restore points until the
            # page reaches points older than 8 days (max 5000). Only the fields needed for
            # the RPO check are kept, so the HTML snapshot stays small.
            $rpCutoff = (Get-Date).ToUniversalTime().AddDays(-8)
            $rpRows = @(); $rpSkip = 0; $rpFailed = $false
            do {
                $rpPage = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path ('/api/v1/restorePoints?skip={0}&limit=500&orderAsc=false' -f $rpSkip)
                if ($rpPage -is [hashtable] -and $rpPage.ContainsKey('_error')) { $rpFailed = $true; break }
                $rpPageRows = @($rpPage.data)
                $rpRows += @($rpPageRows | ForEach-Object {
                    [pscustomobject]@{ id = $_.id; name = $_.name; creationTime = $_.creationTime; backupObjectId = $_.backupObjectId; backupId = $_.backupId; platformName = $_.platformName; type = $_.type; malwareStatus = $_.malwareStatus }
                })
                $rpSkip += 500
                $oldest = $null
                if ($rpPageRows.Count -gt 0) { try { $oldest = ([datetime]$rpPageRows[-1].creationTime).ToUniversalTime() } catch { $oldest = $null } }
            } while ($rpPageRows.Count -eq 500 -and $rpRows.Count -lt 5000 -and ($null -eq $oldest -or $oldest -gt $rpCutoff))
            if ($rpFailed -and $rpRows.Count -eq 0) { $result['restorePointsRecent'] = $rpPage }
            else { $result['restorePointsRecent'] = @{ data = @($rpRows); cutoffUtc = $rpCutoff.ToString('o') } }

            # Backup session summary (last 30 days, data-protection sessions only).
            # System tasks (configuration resynchronize, discovery, retention, ...) are excluded so the
            # success rate reflects backups. Sessions are paged in batches of 1000 (max 20000) and
            # summarised here, so the browser only receives daily/per-job totals and the latest problems.
            $protTypes = @('BackupJob','BackupCopyJob','ReplicaJob','AgentBackup','AgentPolicy','EndpointBackup','SqlLogBackup','OracleLogBackup','PostgreSqlLogBackup','CopyBackup','UnstructuredDataBackupCopy','PlatformBackupJob','PlatformSnapshotJob','PlatformSnapshotCopyJob','ArchiveBackup')
            $sumSinceUtc = (Get-Date).ToUniversalTime().AddDays(-30)
            $sumSince = [Uri]::EscapeDataString($sumSinceUtc.ToString('yyyy-MM-ddTHH:mm:ssZ'))
            $typeQs = ($protTypes | ForEach-Object { 'typeFilter=' + $_ }) -join '&'
            $sumMax = 20000; $sumPage = 1000
            $daily = @{}; $perJob = @{}; $problems = New-Object System.Collections.ArrayList
            $bkList = New-Object System.Collections.ArrayList
            $sumCount = 0; $sumOk = 0; $sumWarn = 0; $sumFail = 0; $sumOther = 0
            $oldestSeen = $null; $newestSeen = $null; $sumMode = 'server-filtered'; $sumError = $null
            $toDate = {
                param($v)
                if ($v -is [datetime]) { return $v.ToUniversalTime() }
                try { return ([datetimeoffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime } catch { return $null }
            }
            foreach ($attempt in 1..2) {
                $skip = 0; $pagesOk = $true
                do {
                    $q = if ($attempt -eq 1) { "/api/v1/sessions?skip=$skip&limit=$sumPage&orderColumn=CreationTime&orderAsc=false&createdAfterFilter=$sumSince&$typeQs" }
                         else { "/api/v1/sessions?skip=$skip&limit=$sumPage&orderColumn=CreationTime&orderAsc=false&createdAfterFilter=$sumSince" }
                    $pg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $q
                    if ($pg -is [hashtable] -and $pg.ContainsKey('_error')) { $pagesOk = $false; $sumError = $pg._error; break }
                    $rows = @($pg.data)
                    foreach ($s in $rows) {
                        $stype = [string]$s.sessionType
                        if ($protTypes -notcontains $stype) { continue }
                        if ($bkList.Count -lt 500) { [void]$bkList.Add($s) }
                        $res = if ($s.result -and $s.result.PSObject.Properties['result']) { [string]$s.result.result } else { [string]$s.result }
                        $t = & $toDate $s.creationTime
                        $sumCount++
                        if ($t) {
                            if ($null -eq $oldestSeen -or $t -lt $oldestSeen) { $oldestSeen = $t }
                            if ($null -eq $newestSeen -or $t -gt $newestSeen) { $newestSeen = $t }
                            $dk = $t.ToLocalTime().ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                            if (-not $daily.ContainsKey($dk)) { $daily[$dk] = @{ ok = 0; warn = 0; fail = 0 } }
                        }
                        $jobName = ([string]$s.name) -replace '\s*\((Incremental|Full|Synthetic Full|Active Full|Transform|Retry\s*\d*)\)\s*$', ''
                        $jk = $jobName.Trim().ToLowerInvariant()
                        if (-not $perJob.ContainsKey($jk)) { $perJob[$jk] = @{ name = $jobName.Trim(); type = $stype; total = 0; ok = 0; warn = 0; fail = 0; last = $null; lastResult = $null; durSum = 0.0; durN = 0; lastDur = $null } }
                        $e = $perJob[$jk]; $e.total++
                        $dur = $null; $te = & $toDate $s.endTime
                        if ($t -and $te -and $te -gt $t -and $res -match '^(Success|Warning|Failed)$') { $dur = ($te - $t).TotalSeconds; $e.durSum += $dur; $e.durN++ }
                        switch -Regex ($res) {
                            '^Success$' { $sumOk++; $e.ok++; if ($t) { $daily[$dk].ok++ } }
                            '^Warning$' { $sumWarn++; $e.warn++; if ($t) { $daily[$dk].warn++ } }
                            '^Failed$'  { $sumFail++; $e.fail++; if ($t) { $daily[$dk].fail++ } }
                            default     { $sumOther++ }
                        }
                        if ($t -and ($null -eq $e.last -or $t -gt $e.last)) { $e.last = $t; $e.lastResult = $res; $e.lastDur = $dur }
                        if ($res -match '^(Warning|Failed)$' -and $problems.Count -lt 100) {
                            [void]$problems.Add([ordered]@{ id = [string]$s.id; name = [string]$s.name; sessionType = $stype; creationTime = $s.creationTime; endTime = $s.endTime; result = @{ result = $res; message = [string]$s.result.message } })
                        }
                    }
                    $skip += $sumPage
                    Write-Host "  [..] Backup sessions (last 30 days): $sumCount collected" -ForegroundColor DarkGray
                } while ($rows.Count -eq $sumPage -and $skip -lt $sumMax)
                if ($pagesOk) { if ($attempt -eq 2) { $sumMode = 'client-filtered' }; break }
                Write-Host "  [..] Session type filter not accepted ($sumError) - retrying without it" -ForegroundColor DarkGray
                $daily = @{}; $perJob = @{}; $problems.Clear(); $bkList.Clear(); $sumCount = 0; $sumOk = 0; $sumWarn = 0; $sumFail = 0; $sumOther = 0; $oldestSeen = $null; $newestSeen = $null
            }
            if ($pagesOk) {
                Write-Host "  [OK] Backup sessions (last 30 days): $sumCount ($sumOk success, $sumWarn warning, $sumFail failed)" -ForegroundColor Green
                $result['sessionSummary'] = [ordered]@{
                    mode = $sumMode
                    sinceUtc = $sumSinceUtc.ToString('o')
                    truncated = ($skip -ge $sumMax)
                    count = $sumCount; success = $sumOk; warning = $sumWarn; failed = $sumFail; other = $sumOther
                    oldestUtc = if ($oldestSeen) { $oldestSeen.ToString('o') } else { $null }
                    newestUtc = if ($newestSeen) { $newestSeen.ToString('o') } else { $null }
                    daily = @($daily.GetEnumerator() | Sort-Object Name | ForEach-Object { [ordered]@{ date = $_.Name; ok = $_.Value.ok; warn = $_.Value.warn; fail = $_.Value.fail } })
                    perJob = @($perJob.Values | ForEach-Object { [ordered]@{ name = $_.name; type = $_.type; total = $_.total; ok = $_.ok; warn = $_.warn; fail = $_.fail; last = if ($_.last) { $_.last.ToString('o') } else { $null }; lastResult = $_.lastResult; avgDur = if ($_.durN -gt 0) { [math]::Round($_.durSum / $_.durN) } else { $null }; runs = $_.durN; lastDur = if ($null -ne $_.lastDur) { [math]::Round($_.lastDur) } else { $null } } })
                    problems = @($problems)
                }
                # Sessions page: show the newest 500 backup sessions instead of the newest 500 sessions of all
                # types (system resync/discovery tasks would otherwise push most backup sessions out of the list).
                $curSess = $result['sessions']
                $curBk = 0
                if ($curSess -and -not ($curSess -is [hashtable] -and $curSess.ContainsKey('_error'))) { $curBk = @($curSess.data | Where-Object { $protTypes -contains [string]$_.sessionType }).Count }
                if ($bkList.Count -gt 0 -and $bkList.Count -ge $curBk) {
                    $result['sessions'] = @{ data = @($bkList); pagination = @{ total = $bkList.Count; count = $bkList.Count }; backupOnly = $true }
                    Write-Host "  [OK] Sessions list: newest $($bkList.Count) backup sessions" -ForegroundColor Green
                }
            } else {
                $result['sessionSummary'] = @{ _error = $sumError }
            }

            # Session logs for the most recent warning/failed sessions only (max 8),
            # so the report can show the failing step instead of a one-line message.
            # Read-only operation: Get Session Logs (GET /api/v1/sessions/{id}/logs).
            $sessionLogRows = @()
            $sessResp = $result['sessions']
            if ($sessResp -and -not ($sessResp -is [hashtable] -and $sessResp.ContainsKey('_error'))) {
                $problemSessions = @(@($sessResp.data) | Where-Object {
                    $r = if ($_.result -and $_.result.result) { [string]$_.result.result } else { [string]$_.result }
                    $r -match '^(Warning|Failed)$'
                } | Select-Object -First 8)
                foreach ($ps in $problemSessions) {
                    if (-not $ps.id) { continue }
                    Write-Host "  [..] Fetching log for session $($ps.name)" -ForegroundColor DarkGray
                    $logResp = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path ('/api/v1/sessions/{0}/logs' -f [Uri]::EscapeDataString([string]$ps.id))
                    if ($logResp -is [hashtable] -and $logResp.ContainsKey('_error')) { continue }
                    $records = @($logResp.records)
                    if ($records.Count -eq 0) { $records = @($logResp.data) }
                    $bad = @($records | Where-Object { [string]$_.status -match 'Fail|Warn|Error' } | Select-Object -First 5 | ForEach-Object {
                        @{ status = [string]$_.status; title = [string]$_.title; description = [string]$_.description; time = $_.updateTime }
                    })
                    $sessionLogRows += @{ sessionId = [string]$ps.id; name = [string]$ps.name; records = @($bad) }
                }
            }
            $result['sessionLogs'] = @{ data = @($sessionLogRows) }

            # RBAC role enrichment: VBR 13 REST API returns assigned roles in
            # /api/v1/security/users as roles[].name. If a particular object
            # has no embedded role data, query its documented per-object roles endpoint.
            $securityUsersResponse = $result['securityUsers']
            if ($securityUsersResponse -is [hashtable] -and -not $securityUsersResponse.ContainsKey('_error')) {
                $securityUserRows = @($securityUsersResponse.data)
                if ($securityUserRows.Count -eq 0 -and $securityUsersResponse -is [System.Array]) {
                    $securityUserRows = @($securityUsersResponse)
                }
                foreach ($securityUser in $securityUserRows) {
                    $assignedRoles = @($securityUser.roles)
                    if ($assignedRoles.Count -eq 0 -and $securityUser.id) {
                        $rolePath = '/api/v1/security/users/{0}/roles' -f [Uri]::EscapeDataString([string]$securityUser.id)
                        $roleResponse = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $rolePath
                        if ($roleResponse -isnot [hashtable] -or -not $roleResponse.ContainsKey('_error')) {
                            $assignedRoles = @($roleResponse.roles)
                        }
                    }
                    $roleNames = @($assignedRoles | ForEach-Object { $_.name } | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                    $roleDescriptions = @($assignedRoles | ForEach-Object { $_.description } | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                    $securityUser | Add-Member -NotePropertyName role -NotePropertyValue ($roleNames -join ', ') -Force
                    $securityUser | Add-Member -NotePropertyName roleDescription -NotePropertyValue ($roleDescriptions -join '; ') -Force
                    $securityUser | Add-Member -NotePropertyName roleSource -NotePropertyValue $(if (@($securityUser.roles).Count -gt 0) { 'Users endpoint' } elseif ($roleNames.Count -gt 0) { 'User roles endpoint' } else { 'Not returned by API' }) -Force
                }
                if ($securityUsersResponse -is [hashtable]) {
                    $securityUsersResponse['data'] = @($securityUserRows)
                    $result['securityUsers'] = $securityUsersResponse
                }
            }

            # Retrieve every page of WAN Accelerator inventory. Keep an API error distinct
            # from an empty successful collection so the UI never reports false absence.
            $wanRows = @()
            $wanSkip = 0
            $wanFailed = $false
            do {
                $wanPage = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path ("/api/v1/backupInfrastructure/wanAccelerators?skip={0}&limit=200" -f $wanSkip)
                if ($wanPage -is [hashtable] -and $wanPage.ContainsKey('_error')) {
                    $result['wanAccelerators'] = $wanPage
                    $wanFailed = $true
                    break
                }
                $wanPageRows = @($wanPage.data)
                if ($wanPage -is [System.Array]) { $wanPageRows = @($wanPage) }
                $wanRows += $wanPageRows
                $wanSkip += 200
            } while ($wanPageRows.Count -eq 200)
            if (-not $wanFailed) { $result['wanAccelerators'] = @{ data = @($wanRows) } }

            # Retrieve all pages for license instance and socket inventories.
            # Each optional collection is isolated so one endpoint failure does not
            # interrupt the remaining VBR data collection.
            foreach ($licenseCollection in @(
                @{ Key = 'licenseInstances'; Path = '/api/v1/license/instances' },
                @{ Key = 'licenseSockets'; Path = '/api/v1/license/sockets' }
            )) {
                $allLicenseRows = @()
                $skip = 0
                do {
                    $pagePath = '{0}?skip={1}&limit=200' -f $licenseCollection.Path, $skip
                    $page = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $pagePath
                    if ($page -is [hashtable] -and $page.ContainsKey('_error')) {
                        if ($skip -eq 0) { $result[$licenseCollection.Key] = $page }
                        break
                    }
                    $pageRows = @($page.data)
                    if ($page -is [System.Array]) { $pageRows = @($page) }
                    $allLicenseRows += $pageRows
                    $skip += 200
                } while ($pageRows.Count -eq 200)
                if ($allLicenseRows.Count -gt 0) {
                    $result[$licenseCollection.Key] = @{ data = @($allLicenseRows) }
                }
            }

            foreach ($k in $fallbackEndpoints.Keys) {
                $r = $result[$k]
                if ($r -is [hashtable] -and $r.ContainsKey('_error')) {
                    Write-Host "  [..] $k failed on primary path - trying legacy path" -ForegroundColor DarkGray
                    $alt = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $fallbackEndpoints[$k]
                    if (-not ($alt -is [hashtable] -and $alt.ContainsKey('_error'))) { $result[$k] = $alt }
                }
            }

            # Inventory source records only describe configured shares. Browse each
            # share to calculate recursive file/folder counts and logical data size.
            $nasStats = @()
            $nasSources = @()
            if ($result['inventoryUnstructured'] -and $result['inventoryUnstructured'].data) {
                $nasSources = @($result['inventoryUnstructured'].data | Where-Object {
                    $_.type -in @('SMBShare','NFSShare','NASFiler','SANSMBShare','SANNFSShare')
                })
            }
            if ($BrowseNasShares) {
                foreach ($share in $nasSources) {
                    Write-Host "  [..] Browsing NAS share $($share.name) (full file count - can take a while)" -ForegroundColor DarkGray
                    $nasStats += Get-VbrUnstructuredShareStats -BaseUrl $baseUrl -Token $token -Share $share
                }
            } elseif ($nasSources.Count) {
                # Fast path: VBR already records the data size each share task processed during its
                # last backup (progress.processedSize). Read the recent task sessions (newest first,
                # last 14 days, max 5000) and take the latest file-backup task of every path under
                # each share. File and folder counts are only available with -BrowseNasShares.
                Write-Host "  [..] NAS share sizes from the latest backup tasks" -ForegroundColor DarkGray
                $nasTasks = New-Object System.Collections.ArrayList
                $nasSince = (Get-Date).ToUniversalTime().AddDays(-14)
                $parseUtc = {
                    param($v)
                    if ($v -is [datetime]) { return $v.ToUniversalTime() }
                    try { return ([datetimeoffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime } catch { return $null }
                }
                for ($tskip = 0; $tskip -lt 5000; $tskip += 1000) {
                    $tpg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path "/api/v1/taskSessions?skip=$tskip&limit=1000&orderAsc=false"
                    if ($tpg -is [hashtable] -and $tpg.ContainsKey('_error')) { break }
                    $trows = @($tpg.data)
                    foreach ($t in $trows) {
                        if ([string]$t.platformType -eq 'UnstructuredData' -and [string]$t.sessionType -eq 'BackupJob' -and
                            $t.progress -and [double]$t.progress.processedSize -gt 0) { [void]$nasTasks.Add($t) }
                    }
                    if ($trows.Count -lt 1000) { break }
                    $oldestTask = $trows | ForEach-Object { & $parseUtc $_.creationTime } | Where-Object { $_ } | Sort-Object | Select-Object -First 1
                    if ($oldestTask -and $oldestTask -lt $nasSince) { break }
                }
                foreach ($share in $nasSources) {
                    $sp = ([string]$share.path).TrimEnd('\', '/').ToLowerInvariant()
                    $latest = @{}
                    foreach ($t in $nasTasks) {
                        $tn = ([string]$t.name).TrimEnd('\', '/').ToLowerInvariant()
                        if (-not ($tn -eq $sp -or $tn.StartsWith($sp + '\') -or $tn.StartsWith($sp + '/'))) { continue }
                        $tt = & $parseUtc $t.creationTime
                        if (-not $latest.ContainsKey($tn) -or ($tt -and $tt -gt $latest[$tn].time)) { $latest[$tn] = @{ time = $tt; size = [long]$t.progress.processedSize } }
                    }
                    $found = @($latest.Values)
                    $lastTime = $found | ForEach-Object { $_.time } | Where-Object { $_ } | Sort-Object | Select-Object -Last 1
                    $nasStats += [pscustomobject][ordered]@{
                        id = [string]$share.id; name = [string]$share.name; path = [string]$share.path; type = [string]$share.type
                        totalSizeBytes = if ($found.Count) { [long](($found | ForEach-Object { $_.size } | Measure-Object -Sum).Sum) } else { $null }
                        filesCount = $null; foldersCount = $null
                        browseStatus = if ($found.Count) { 'From last backup' } else { 'No recent backup' }
                        sizeSource = 'lastBackupTask'
                        lastBackupUtc = if ($lastTime) { $lastTime.ToString('o') } else { $null }
                        error = $null
                    }
                }
            }
            $result['inventoryUnstructuredStats'] = @{ data = @($nasStats) }

            # ── Complete backup-object list (the first request returns at most 200) ──
            if ($result['backupObjects'] -and $result['backupObjects'].pagination -and
                [int]$result['backupObjects'].pagination.total -gt @($result['backupObjects'].data).Count) {
                $boAll = New-Object System.Collections.ArrayList
                foreach ($o in @($result['backupObjects'].data)) { [void]$boAll.Add($o) }
                $boTotal = [int]$result['backupObjects'].pagination.total
                for ($bskip = $boAll.Count; $bskip -lt [math]::Min($boTotal, 20000); $bskip += 1000) {
                    Write-Host "  [..] Backup objects: $bskip of $boTotal" -ForegroundColor DarkGray
                    $bpg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path "/api/v1/backupObjects?skip=$bskip&limit=1000"
                    if ($bpg -is [hashtable] -and $bpg.ContainsKey('_error')) { break }
                    $brows = @($bpg.data); foreach ($o in $brows) { [void]$boAll.Add($o) }
                    if ($brows.Count -eq 0) { break }
                }
                $result['backupObjects'] = @{ data = @($boAll); pagination = @{ total = $boTotal; count = $boAll.Count; skip = 0; limit = $boAll.Count } }
            }

            # ── Virtual machine inventory (for protected vs unprotected counts) ──
            # VMware: GET inventory objects of each vCenter / standalone host, VirtualMachine type only.
            # Hyper-V: inventory query (read-only POST) of each SCVMM, cluster or standalone host.
            # Only name, ID, host and power state are kept; max 20000 VMs per platform.
            $vmList = New-Object System.Collections.ArrayList
            $vmSeen = New-Object 'System.Collections.Generic.HashSet[string]'
            $vmErrors = New-Object System.Collections.ArrayList
            $addVm = {
                param($o, $plat, $src)
                $key = $plat + '|' + ([string]$(if ($o.objectId) { $o.objectId } elseif ($o.urn) { $o.urn } else { $o.name })).ToLowerInvariant()
                if ($vmSeen.Add($key)) {
                    [void]$vmList.Add([pscustomobject]@{ platform = $plat; name = [string]$o.name; objectId = [string]$o.objectId; hostName = [string]$o.hostName; powerState = [string]$o.powerState; source = $src })
                }
            }
            $viRoots = @()
            if ($result['inventoryVmware'] -and $result['inventoryVmware'].data) {
                $viRoots = @($result['inventoryVmware'].data | Where-Object { $_.type -in @('vCenterServer', 'Host') } | ForEach-Object { [string]$_.name } | Where-Object { $_ } | Select-Object -Unique)
            }
            foreach ($vc in $viRoots) {
                Write-Host "  [..] Listing VMs on $vc" -ForegroundColor DarkGray
                $vskip = 0
                do {
                    $vpg = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path "/api/v1/inventory/vmware/hosts/$([Uri]::EscapeDataString($vc))?typeFilter=VirtualMachine&skip=$vskip&limit=1000"
                    if ($vpg -is [hashtable] -and $vpg.ContainsKey('_error')) { [void]$vmErrors.Add("VMware $vc - $($vpg._error)"); break }
                    $vrows = @($vpg.data)
                    foreach ($o in $vrows) { if ([string]$o.type -eq 'VirtualMachine') { & $addVm $o 'VMware' $vc } }
                    $vskip += 1000
                } while ($vrows.Count -eq 1000 -and $vskip -lt 20000)
            }
            $hvRoots = @()
            if ($result['managed'] -and $result['managed'].data) {
                # Query SCVMM and clusters first; standalone hosts after (duplicates are skipped).
                $hvRoots = @($result['managed'].data | Where-Object { [string]$_.type -match '^(Scvmm|HvCluster|HvServer)$' } |
                    Sort-Object @{ Expression = { switch -Regex ([string]$_.type) { '^Scvmm$' { 0 } '^HvCluster$' { 1 } default { 2 } } } } |
                    ForEach-Object { [string]$_.name } | Where-Object { $_ } | Select-Object -Unique)
            }
            foreach ($hv in $hvRoots) {
                Write-Host "  [..] Listing VMs on $hv" -ForegroundColor DarkGray
                $hskip = 0
                do {
                    $body = @{ pagination = @{ skip = $hskip; limit = 1000 }; hierarchyType = 'HostsAndVms' }
                    $hpg = Invoke-VbrApiPost -BaseUrl $baseUrl -Token $token -Path "/api/v1/inventory/$([Uri]::EscapeDataString($hv))" -Body $body
                    if ($hpg -is [hashtable] -and $hpg.ContainsKey('_error')) { [void]$vmErrors.Add("Hyper-V $hv - $($hpg._error)"); break }
                    $hrows = @($hpg.data)
                    foreach ($o in $hrows) { if ([string]$o.type -match '^(VirtualMachine|VM)$') { & $addVm $o 'HyperV' $hv } }
                    $hskip += 1000
                } while ($hrows.Count -eq 1000 -and $hskip -lt 20000)
            }
            $result['vmInventory'] = @{ data = @($vmList); roots = @($viRoots + $hvRoots); errors = @($vmErrors) }
            if ($viRoots.Count + $hvRoots.Count) {
                Write-Host "  [OK] Virtual machines found: $($vmList.Count)$(if ($vmErrors.Count) { " ($($vmErrors.Count) host(s) could not be listed)" })" -ForegroundColor Green
            }

            # Repository detail responses can contain provider-specific gateway
            # selection fields omitted from the collection endpoint. Fetch each
            # repository independently so one unsupported detail does not stop others.
            $repoDetails = @()
            foreach ($repository in @($result['repos'].data)) {
                if ($repository.id) {
                    $detailPath = '/api/v1/backupInfrastructure/repositories/{0}' -f [Uri]::EscapeDataString([string]$repository.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $repoDetails += $detail
                    }
                }
            }
            $result['repoDetails'] = @{ data = @($repoDetails) }

            # Job inventory is an optional REST request. This endpoint previously
            # timed out in this environment, so failures are isolated and the
            # dashboard continues to use job states/session history as its fallback.
            $result['jobs'] = $result['jobInventory']

            # Supplement job discovery for platform/job types that may not be
            # included consistently in the unfiltered collection response.
            # Both requests use documented /api/v1/jobs typeFilter values.
            $jobTypeSupplement = @()
            foreach ($jobType in @('ProxmoxBackupJob','IrisBackup')) {
                $supplement = Invoke-VbrApi -BaseUrl $baseUrl -Token $token `
                    -Path ("/api/v1/jobs?typeFilter={0}&limit=200" -f $jobType)
                if ($supplement -and -not ($supplement -is [hashtable] -and $supplement.ContainsKey('_error'))) {
                    $jobTypeSupplement += @($supplement.data)
                }
            }
            $result['jobTypeSupplement'] = @{ data = @($jobTypeSupplement) }

            # Fetch details for jobs from both the primary and supplemental lists.
            $allJobRecords = @($result['jobInventory'].data) + @($jobTypeSupplement)
            $uniqueJobRecords = @($allJobRecords | Where-Object { $_.id } |
                Group-Object { [string]$_.id } | ForEach-Object { $_.Group[0] })
            $jobDetails = @()
            foreach ($job in $uniqueJobRecords) {
                if ($job.id) {
                    $detailPath = '/api/v1/jobs/{0}' -f [Uri]::EscapeDataString([string]$job.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $jobDetails += $detail
                    }
                }
            }
            $result['jobDetails'] = @{ data = @($jobDetails) }

            # The documented VBR REST job detail model does not include the
            # VMware backup proxy assignment. Export VMware job configuration
            # through the documented Automation REST endpoint, which includes
            # storage.backupProxies. This is read-only and isolated from other data.
            $vmwareJobIds = @($result['jobInventory'].data | Where-Object {
                $_.id -and $_.type -eq 'VSphereBackup'
            } | ForEach-Object { [string]$_.id })
            $jobExports = @()
            if ($vmwareJobIds.Count -gt 0) {
                $exportResponse = Invoke-VbrApiPost -BaseUrl $baseUrl -Token $token `
                    -Path '/api/v1/automation/jobs/export' -Body @{ ids = $vmwareJobIds }
                if ($exportResponse -and -not ($exportResponse -is [hashtable] -and $exportResponse.ContainsKey('_error'))) {
                    if ($exportResponse.jobs) { $jobExports = @($exportResponse.jobs) }
                    elseif ($exportResponse.data) { $jobExports = @($exportResponse.data) }
                }
                else {
                    Write-Host '  [..] VMware job export unavailable; backup proxy settings will show as unavailable.' -ForegroundColor DarkGray
                }
            }
            $result['jobExports'] = @{ data = @($jobExports) }

            # Replica restore points are fetched per replica (maximum 200 each).
            $replicaPoints = @()
            foreach ($replica in @($result['replicas'].data)) {
                if ($replica.id) {
                    $rpPath = '/api/v1/replicas/{0}/replicaPoints?limit=200&orderAsc=false' -f [Uri]::EscapeDataString([string]$replica.id)
                    $rp = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $rpPath
                    if (-not ($rp -is [hashtable] -and $rp.ContainsKey('_error'))) {
                        $replicaPoints += @($rp.data)
                    }
                }
            }
            $result['replicaPoints'] = @{ data = @($replicaPoints) }

            $managedDetails = @()
            foreach ($server in @($result['managed'].data)) {
                if ($server.id) {
                    $detailPath = '/api/v1/backupInfrastructure/managedServers/{0}' -f [Uri]::EscapeDataString([string]$server.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $managedDetails += $detail
                    }
                }
            }
            $result['managedDetails'] = @{ data = @($managedDetails) }

            $sobrDetails = @()
            foreach ($sobrItem in @($result['sobr'].data)) {
                if ($sobrItem.id) {
                    $detailPath = '/api/v1/backupInfrastructure/scaleOutRepositories/{0}' -f [Uri]::EscapeDataString([string]$sobrItem.id)
                    $detail = Invoke-VbrApi -BaseUrl $baseUrl -Token $token -Path $detailPath
                    if (-not ($detail -is [hashtable] -and $detail.ContainsKey('_error'))) {
                        $sobrDetails += $detail
                    }
                }
            }
            $result['sobrDetails'] = @{ data = @($sobrDetails) }

            $result['_apiVersion'] = $script:ApiVersion

            $outJson  = $result | ConvertTo-Json -Depth 20 -Compress
            $outBytes = [System.Text.Encoding]::UTF8.GetBytes($outJson)
            $resp.ContentType     = 'application/json; charset=utf-8'
            $resp.ContentLength64 = $outBytes.Length
            $resp.OutputStream.Write($outBytes, 0, $outBytes.Length)
            Write-Host "  [OK] All data sent to browser." -ForegroundColor Green

        } catch {
            $errObj   = @{ error = $_.Exception.Message } | ConvertTo-Json
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errObj)
            $resp.StatusCode      = 500
            $resp.ContentType     = 'application/json'
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
            Write-Host "  [ERR] $($_.Exception.Message)" -ForegroundColor Red
        }

        $resp.OutputStream.Close()
        continue
    }

    # ── Direct PDF save: render the report HTML with headless Edge/Chrome ───
    if ($path -eq '/api/pdf' -and $req.HttpMethod -eq 'POST') {
        $pdfTmp = $null
        try {
            # Only the dashboard itself may call this (custom header forces a CORS preflight for other sites).
            $origin = [string]$req.Headers['Origin']
            if ($req.Headers['X-VeeamScope'] -ne '1' -or ($origin -and $origin -notmatch "^http://(localhost|127\.0\.0\.1):$ListenPort$")) {
                $resp.StatusCode = 403; $resp.OutputStream.Close(); continue
            }
            $browserExe = Find-PdfBrowser
            if (-not $browserExe) { throw 'Microsoft Edge or Google Chrome was not found, so the PDF cannot be created directly.' }
            $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $reportHtml = $reader.ReadToEnd(); $reader.Close()
            if ($reportHtml.Length -lt 100) { throw 'Empty report.' }
            $pdfTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('VeeamScope_pdf_' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $pdfTmp -Force | Out-Null
            $htmlFile = Join-Path $pdfTmp 'report.html'
            $pdfFile  = Join-Path $pdfTmp 'report.pdf'
            [System.IO.File]::WriteAllText($htmlFile, $reportHtml, (New-Object System.Text.UTF8Encoding($false)))
            $fileUri = ([Uri]$htmlFile).AbsoluteUri
            $profileDir = Join-Path $pdfTmp 'profile'
            $argLine = ('--headless --disable-gpu --disable-logging --log-level=3 --no-first-run --no-default-browser-check --disable-extensions --disable-sync ' +
                        '--run-all-compositor-stages-before-draw --no-pdf-header-footer --print-to-pdf-no-header ' +
                        '"--user-data-dir={0}" "--print-to-pdf={1}" "{2}"') -f $profileDir, $pdfFile, $fileUri
            Write-Host "  [..] Creating PDF report" -ForegroundColor DarkGray
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $browserExe; $psi.Arguments = $argLine
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            # Capture the browser's own console chatter (Edge prints harmless internal errors) instead of
            # letting it appear in the VeeamScope window. Both streams are drained asynchronously.
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $null = $proc.StandardOutput.ReadToEndAsync(); $null = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit(90000)) { try { $proc.Kill() } catch { }; throw 'The browser did not finish the PDF within 90 seconds.' }
            # Edge can hand the job to a child process; wait briefly for the file to appear.
            for ($w = 0; $w -lt 40 -and -not ((Test-Path $pdfFile) -and (Get-Item $pdfFile).Length -gt 0); $w++) { Start-Sleep -Milliseconds 250 }
            if (-not (Test-Path $pdfFile) -or (Get-Item $pdfFile).Length -eq 0) { throw 'The browser did not produce a PDF file.' }
            $pdfBytes = [System.IO.File]::ReadAllBytes($pdfFile)
            $resp.ContentType     = 'application/pdf'
            $resp.ContentLength64 = $pdfBytes.Length
            $resp.OutputStream.Write($pdfBytes, 0, $pdfBytes.Length)
            Write-Host "  [OK] PDF report created ($([math]::Round($pdfBytes.Length / 1KB)) KB)" -ForegroundColor Green
        } catch {
            Write-Host "  [!] PDF: $($_.Exception.Message) - falling back to the print dialog" -ForegroundColor DarkYellow
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes((@{ error = $_.Exception.Message } | ConvertTo-Json -Compress))
            $resp.StatusCode      = 500
            $resp.ContentType     = 'application/json'
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
        } finally {
            if ($pdfTmp) { Start-Sleep -Milliseconds 300; Remove-Item -LiteralPath $pdfTmp -Recurse -Force -ErrorAction SilentlyContinue }
        }
        $resp.OutputStream.Close()
        continue
    }

    # ── Lazy-load endpoint for on-demand data (restore points, etc.) ────────
    if ($path -eq '/api/fetch' -and $req.HttpMethod -eq 'GET') {
        try {
            $apiPath = $req.QueryString['path']
            if (-not $apiPath)         { throw "Missing ?path= parameter" }
            if (-not $script:vbrToken) { throw "Not connected — call /api/connect first" }
            try {
                $raw = [VbrHttp]::Get("$script:vbrBaseUrl$apiPath", $script:vbrToken, $script:ApiVersion)
            } catch {
                if ($_.Exception.Message -notmatch '401|Unauthorized') { throw }
                # VBR access tokens expire. Re-authenticate with the credentials held
                # in process memory from the successful Connect operation, then retry once.
                $authBody = "grant_type=password&username=$([Uri]::EscapeDataString($script:vbrUser))&password=$([Uri]::EscapeDataString($script:vbrPass))"
                $authJson = [VbrHttp]::Post("$script:vbrBaseUrl/api/oauth2/token", $authBody, "application/x-www-form-urlencoded", $script:ApiVersion)
                $authResp = $authJson | ConvertFrom-Json
                if (-not $authResp.access_token) { throw "Re-authentication failed: $authJson" }
                $script:vbrToken = $authResp.access_token
                $raw = [VbrHttp]::Get("$script:vbrBaseUrl$apiPath", $script:vbrToken, $script:ApiVersion)
            }
            $outBytes = [System.Text.Encoding]::UTF8.GetBytes($raw)
            $resp.ContentType     = 'application/json; charset=utf-8'
            $resp.ContentLength64 = $outBytes.Length
            $resp.OutputStream.Write($outBytes, 0, $outBytes.Length)
        } catch {
            $errObj   = @{ error = $_.Exception.Message } | ConvertTo-Json
            $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errObj)
            $resp.StatusCode      = 500
            $resp.ContentType     = 'application/json'
            $resp.ContentLength64 = $errBytes.Length
            $resp.OutputStream.Write($errBytes, 0, $errBytes.Length)
        }
        $resp.OutputStream.Close()
        continue
    }

    # ── 404 ─────────────────────────────────────────────────────────────────
    $resp.StatusCode = 404
    $resp.OutputStream.Close()
    } catch {
        # One failed request (for example the browser closed the connection) must never stop the server.
        Write-Host "  [!] Request $($req.HttpMethod) $($req.Url.LocalPath) failed: $($_.Exception.Message)" -ForegroundColor DarkYellow
        try { $resp.Abort() } catch { }
    }
}
