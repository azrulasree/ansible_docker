# Secrets live here on the server and are git-ignored.
# The container mounts this directory read-only and copies what it needs
# (with the right owner and 0600 mode) into its own home directory.

ssh/          private keys for target hosts and for git over ssh
vault/        .vault_pass for ansible-vault

# create the deploy keypair + set permissions
docker compose run --rm keygen

# create the vault password file (prints it once - store it in your password manager)
docker compose run --rm vaultpass

# hand the public key to your targets:
#   Linux        -> ssh-copy-id -i secrets/ssh/id_ed25519.pub ansible@<host>
#   Cisco IOS    -> username ansible privilege 15 + ip ssh pubkey-chain
#   git host     -> deploy key with write access if you want `make push` to work

# rotate everything later by replacing the file and `docker compose restart`
