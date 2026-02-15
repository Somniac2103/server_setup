Server SSH Bootstrap Automation

Automated SSH bootstrap for Ubuntu servers.

This script provisions a new administrative user, migrates SSH to a new port safely, installs key-based authentication, generates a local connect command, and prepares a bootstrap repository on the remote system.

It is designed to be:

- Deterministic
- Idempotent where practical
- Lockout-safe during port transition
- Compatible with Ubuntu 24.04 (systemd socket activation)
- What This Script Does
- Connects to a remote Ubuntu server using password SSH
- Creates (or updates) a new sudo administrative user
- Generates a per-host ed25519 SSH key locally
- Installs the public key for the new user
- Safely migrates SSH from the current port to a new port
- Temporarily listens on both ports
- Verifies key login on the new port
- Closes the old port
- Creates a local connect command for easy access
- Clones this repository into /tmp/server-bootstrap on the server

Requirements:

- Local machine
- Ubuntu (Bash 4+)
- ssh
- git
- ssh-keygen
- base64
- setsid
- Remote server
- Ubuntu (tested on 24.04)
- OpenSSH
- systemd with ssh.socket enabled
- sudo installed

Installation

- Clone the repository locally:
- git clone https://github.com/Somniac2103/server_setup.git
- cd server-bootstrap
- chmod +x server_setup.sh

Usage

You can run it interactively:

./server_setup.sh --host 203.0.113.10

Or fully argument-driven:

./server_setup.sh \
  --host 203.0.113.10 \
  --port 22 \
  --root-user root \
  --root-pass 'CurrentRootPassword' \
  --new-user bob \
  --new-pass 'StrongPass123!' \
  --new-port 2244 \
  --repo https://github.com/your-user/your-repo \
  --connect-name connect_server \
  --verbose


If --verbose or --silent is not provided, you will be prompted.

Generated Files:

- Local SSH Key

Keys are stored under:

- ~/.ssh/server_setup_keys/


Example:
connect_server_203_0_113_10_ed25519

Local Connect Command

A convenience command is created:

~/.local/bin/<connect-name>

Example:
connect_server

Which runs:
ssh -i ~/.ssh/server_setup_keys/<key> -p <port> <user>@<host>

If ~/.local/bin is not in your PATH, you will be prompted to add it.

Safety Design

Port migration is handled safely:
- Add new port while keeping old port open
- Restart ssh.socket
- Verify key login on new port
- Remove old port
- Restart ssh.socket again
- This prevents accidental lockout during migration.
- Remote Result After Completion
- New sudo admin user exists
- SSH key authentication works
- SSH listening only on configured port
- /tmp/server-bootstrap contains the cloned repo
- Local connect command available

Security Notes

Current admin password is accepted as-is

New user password must:
- Be at least 10 characters
- Contain upper, lower, number, and symbol

This script does NOT yet:
- Disable root login
- Disable password authentication
- Enforce AllowUsers
- Implement fail2ban

Those controls are part of the Blue Team hardening phase.

Disclaimer

- This script modifies SSH configuration and systemd socket settings.
- Test on non-production systems first.
- You are responsible for access continuity and firewall rules.