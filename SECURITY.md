# Security and privacy

Black Remote grants interactive control of a Mac. Use it only between devices you own or have permission to administer. This is a source release without an independent security audit.

- Keep both machines on a trusted private network. Restrict access to the paired machines. Do not forward the listener to the public internet. The control and video connections use TCP port 48127. Media can use negotiated UDP ports.
- Pair in private. The displayed code represents a randomly generated 32-byte shared key. Anyone who copies it may be able to impersonate a peer. Protect it like a password and never paste it into an issue.
- The code uses TLS 1.2 with a pre-shared key for the reliable connections. That cipher suite does not provide forward secrecy. Media datagrams use directional keys derived with HKDF-SHA256, AES-GCM authentication and replay checks.
- The configured IPv4 addresses are present in the built apps. Only exchange the builds with the intended peer. Keep local settings and build output outside Git.
- The receiving Mac can display private windows and hear shared audio. With microphone forwarding installed, an application using the remote input can cause the viewer's microphone to activate during a session. Review macOS permissions before enabling this.
- **Disconnect** ends a session. **Stop Sharing** stops listening until the next launch. To revoke access, stop sharing and forget the pair on both Macs. If a Mac is lost, revoke it on your private network as well.
- Black Remote does not process your macOS unlock password. The optional unlock action opens Apple's separate Screen Sharing client. It requires its own permissions and network access.

When reporting a problem, use GitHub's private vulnerability reporting option if available. Otherwise open a minimal issue requesting a private contact. Omit credentials, addresses, raw logs, screen recordings and exploit details.
