# Publishing the Daymail source

Start the public repository from a reviewed working-tree snapshot. Every commit in the original 13-commit local history contained a private operations guide. The clean ZIP omits commit records, branches, tags, repository configuration and ignored files. Keep the original checkout private.

On 10 December 2026, Gitleaks 8.30.1 reported zero credential findings in the original commit history and the reachable blob contents. A separate review of paths, domains, mailbox literals, fixture data and commit metadata identified the private guide and the author's email in Git metadata. Source cleanup removed the guide, and the snapshot omits Git author identities. The promotional WebPs contain only image data and the rendering fixtures use fictional mail.

## Review a snapshot

From the Daymail checkout, create an inventory. It includes tracked files and new, untracked source files eligible for Git. Each entry records its executable mode and SHA-256 digest.

```sh
mkdir -p build/publication
python3 scripts/public-source.py inventory > build/publication/source-inventory.json
```

Inspect the inventory and the contents of the listed files. Check new fixtures, screenshots, configuration and documentation for private mail, credentials, personal metadata and infrastructure details. Remove any entry you wish to exclude from the inventory. Then build and scan that exact snapshot.

```sh
python3 scripts/public-source.py export build/publication/source-inventory.json build/publication/Daymail-source.zip
unzip -tq build/publication/Daymail-source.zip
review_dir=$(mktemp -d)
unzip -q build/publication/Daymail-source.zip -d "$review_dir"
gitleaks dir --redact=100 "$review_dir/Daymail"
```

The export stops if a reviewed file has changed. Files added to the checkout after the review stay outside the archive. To start the public history, initialize a new repository in the extracted `Daymail` directory and choose the author identity to publish.

The source includes the vendored public suffix list with its MPL 2.0 notice. Swift dependencies remain upstream references in the lockfiles. The contributor chooses any license grant for Daymail's own source separately.
