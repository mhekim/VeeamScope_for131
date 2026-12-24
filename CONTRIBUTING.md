# Contributing

## Reporting a problem

Open an issue with the VeeamScope version (the About page shows it), the Veeam Backup & Replication version, the PowerShell version, what you did, what you expected and what happened.

**Do not attach a log export, HTML snapshot, PDF or PowerPoint to a public issue.** They hold no passwords, but they do hold the names of your servers, repositories, jobs, hosts and VBR users. Quote the lines that matter, with names changed.

For security problems, do not open a public issue. See [SECURITY.md](SECURITY.md).

## Changing the code

1. For anything larger than a fix, open an issue first.
2. Fork, make a branch, keep the change to one subject.
3. VeeamScope is one PowerShell file with the dashboard (HTML and JavaScript) inside it. Before you open a pull request, check that the script loads, and that the dashboard, the PDF export and the PowerPoint export all show your change without errors.
4. Say in the pull request what you tested on a real backup server, and with which VBR version and REST API revision. A change to collection or to what VBR returns cannot be judged by reading the code alone.

Good to know:

- **REST API only, read only.** All data comes from `GET` requests to the VBR REST API. No SSH, no database queries, no other tools, and nothing that changes the backup server.
- **Say which API revision.** An endpoint you add must exist in the REST API revision the tool targets (currently 1.3-rev3). Link the page of the Veeam REST API reference in your pull request.
- **A failed endpoint must not stop the run.** If VBR answers 403, 404 or 500, record the error and carry on. The page should say what happened in plain words.
- **New data goes everywhere.** If you add something to a page, add it to the PDF and PowerPoint report as well.
- **Keep the script text plain ASCII.** Write other characters as `\uXXXX` escapes. Take care with apostrophes inside the JavaScript strings of the here-string.
- **Versions.** A release gets a new file name (`VeeamScope_revNN.ps1`), the same version in every label inside the script (header, About page and release date, exports), and a new row in the README version table.
- **No wording like "beta" or "preview"** in the script, the exports or the README.
- **No secrets.** Never put passwords, tokens or keys into the collected data, the exports or the log.
- Never put real customer, host, machine or user names in code, comments, screenshots, sample data or commit messages.

Contributions are accepted under the license of this repository.
