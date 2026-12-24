# VeeamScope Rev66

**Backup infrastructure intelligence for Veeam Backup & Replication (VBR).**

VeeamScope is a single PowerShell script. It starts a small local web dashboard, reads your VBR server through the REST API, and turns what it finds into a health check you can read, print and hand over.

> **Rev66 is the final release for REST API 1.3-rev2.** Later versions will target newer API revisions.

---

## What it does

- Connects to the VBR REST API and pulls inventory, jobs, sessions, repositories, proxies, security and license data.
- Shows everything in a dashboard on `http://localhost:8088`.
- Exports the results as a PDF health check, a PowerPoint deck, an HTML snapshot and a support log.

### Dashboard pages

Overview · Backup Server · Config & Security · Security & Compliance · Malware Detection · Jobs · Sessions · Backups · Restore Points · Workload · Managed Servers · Repositories · Scale-Out Repositories · Proxies · WAN Accelerators (appears only when configured) · Replication · License · About

---

## Safety principles

| Principle | What it means |
|---|---|
| **Read-only** | Only GET requests and read-only queries. Nothing is created, edited, started, stopped or deleted. |
| **REST API only** | Connects over HTTPS to port 9419. No SSH, Telnet, WinRM, PS Remoting, WMI or agents. |
| **Credentials never stored** | Kept in memory for the session only, never written to disk. |
| **No names in reports** | Reports show counts, never user names or passwords. |
| **Local only** | The dashboard listens on localhost. |
| **Unprotected items** | Shown as counts only. |

---

## Requirements

| Item | Requirement |
|---|---|
| VBR version | 13.1 or later (tested on 13.1.2.57) |
| REST API | 1.3-rev2 (included with VBR 13.1+) |
| Network | Port 9419 on the VBR server, reachable from this PC |
| PowerShell | Windows PowerShell 5.1 or PowerShell 7 |
| Account | A read-only user. Some security data needs the Backup Administrator role. |
| PDF export | Microsoft Edge or Google Chrome (otherwise the print dialog opens) |

---

## How to run

1. Save `VeeamScope_rev66.ps1` on a PC that can reach the VBR server on port 9419.
2. Open PowerShell and run:

   ```powershell
   .\VeeamScope_rev66.ps1
   ```

3. Open `http://localhost:8088`.
4. Enter the server, port, user and password, then click **Connect & Pull Data**.

If the script is blocked by execution policy:

```powershell
powershell -ExecutionPolicy Bypass -File .\VeeamScope_rev66.ps1
```

### Parameters

| Parameter | What it does |
|---|---|
| `-ListenPort 8089` | Use another local port if 8088 is busy. Default: 8088. |
| `-BrowseNasShares` | Walk every NAS share to count files and folders. Slow on large shares. Without it, sizes come from the latest backup in VBR. |

---

## Exports

| Export | Notes |
|---|---|
| **PDF health check** | Needs Edge or Chrome. Asks for a customer name and a prepared-by name. |
| **PowerPoint (.pptx)** | A summary deck of the same findings. |
| **HTML snapshot** | A standalone copy of the dashboard data. It opens without a VBR connection. |
| **Logs for support** | Everything read from the REST API, as a text file. Passwords, tokens and keys are removed before saving. |

---

## Not available from the REST API (1.3-rev2)

These are shown as **Not available** in the dashboard:

- Tape infrastructure (libraries, media pools, tape jobs)
- CDP policies
- CPU and memory of infrastructure servers (proxies show task slots instead)

---

## Troubleshooting

| Problem | Try |
|---|---|
| Cannot connect | Check that port 9419 is open and the VBR REST API service is running. |
| Port 8088 busy | Run with `-ListenPort 8089`. |
| Some security pages are empty | The account needs the Backup Administrator role for that data. |
| PDF export opens a print dialog | Install Edge or Chrome. |
| Support request | Use **Export Logs** and send the text file. |

---

## Version history

| Revision | Notes |
|---|---|
| **Rev66** | Final release for API 1.3-rev2. Verified on VBR 13.1.2.57. |

---

## Next steps

Support for REST API 1.3-rev3 (VBR 13.2) will be considered once the new API has been checked against a real server.

## Feedback
Free and open source. If you make a change or improvement, I'd love to hear about it: please open an issue or pull request.