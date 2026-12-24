# Security

VeeamScope signs in to Veeam Backup & Replication (VBR) with the account you type in, so please report security problems privately.

Do not open a public issue. Use **Security > Report a vulnerability** in this repository. If that button is not there, open an issue that only asks for a private contact, without any details.

Please include the version (the About page shows it), what an attacker needs, and how to reproduce it. Remove host names, addresses and credentials first.

Only the latest release gets fixes. This is a community project maintained in spare time: there is no guaranteed response time.

## What to know before you run it

- VeeamScope only sends read-only REST API requests (GET) to the VBR server. It does not change anything on the backup server.
- The sign-in uses the OAuth2 password grant. The password is used to get a token and is not written to disk by the tool.
- The connection to VBR accepts any TLS certificate, including the self-signed one that VBR uses by default, and the certificate is not checked. Run VeeamScope only on a network you trust, because someone in the path could read the sign-in.
- The dashboard listens on `localhost` only (default port 8088), so it is not reachable from other computers unless you change that yourself.
- The log export removes passwords, tokens and keys before saving. Check any file before you share it: it can still contain host names, addresses, job names and user names.
- The HTML, PDF and PowerPoint exports contain details of your backup environment, including VBR user names. Treat them as confidential.
- Use a dedicated account for VeeamScope, not a personal one. VBR REST API sign-in does not support multi-factor authentication, so such an account has MFA turned off. Give it as few rights as VBR allows.
- Read the script before you run it. It is a single PowerShell file.
