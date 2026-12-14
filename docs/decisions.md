# Design decisions

## 1. Storage class: S3 Glacier Instant Retrieval
**Decision:** Store the backup in Glacier Instant Retrieval.

**Why:** This bucket is copy 3 of a 3-2-1 strategy. In a normal disk failure, which is rare, the restore comes from the second local disk and the cloud copy is never touched. The cloud copy is only for extreme scenarios, and in those the priority is to get the server running again as fast as possible. Glacier IR combines one of the lowest storage prices with millisecond retrieval, so it fits a copy that is rarely read but has to be available immediately when needed.

**Alternatives considered:** Glacier Deep Archive is cheaper, but restores take 12–48 hours and objects have a 180-day minimum. That delay might be acceptable for a homelab, but not for a small business, which is the target of this template.

**Trade-offs:** Glacier IR has the highest retrieval cost per GB. I accept it because a full cloud restore should only happen in a worst-case scenario.

## 2. Region: eu-south-2 (Spain)
**Decision:** Deploy everything in eu-south-2.

**Why:** It offers every service the project needs, and keeping the data in Spain, inside the EU, fits a project designed for Spanish homelabs and small businesses. Any other region works by changing the configuration.

**Alternatives considered:** Other EU regions such as Ireland or Frankfurt, which are usually slightly cheaper.

**Trade-offs:** Slightly higher prices in exchange for data residency in Spain.

## 3. No administrator credentials in the default profile
**Decision:** Move the administrator access keys from the `[default]` AWS CLI profile to an explicit `[admin]` profile, next to `[backup]`.

**Why:** With admin as the default, a command I expected to be denied would simply succeed, which makes it easy to make mistakes and invalidates permission tests.

**Alternatives considered:** Keeping admin as the default profile.

**Trade-offs:** Every command needs an explicit `--profile backup` or `--profile admin`.

## 4. No version permissions for the `backup` IAM user
**Decision:** The `backup` user cannot list, read or delete object versions.

**Why:** If its access key leaks, an attacker could overwrite or delete the current files, but not the previous versions, which the user cannot even see. Versioning keeps those versions for 90 days, so the data can be recovered by the admin account.

**Trade-offs:** Viewing or restoring old versions always requires the admin account. Protection is limited to the 90-day retention window: an attack noticed later than that would not be recoverable (S3 Object Lock is on the roadmap).

## 5. ~~Encrypted content, readable file names~~ (replaced by decision 7)
**Decision (old):** rclone crypt encrypted the file contents but left file and folder names visible, so it was easy to see what was uploaded.

**Update:** With restic (decision 7) everything is encrypted, names included. To see what is in the backup I use `restic snapshots` and `restic ls` instead of the S3 console.

## 6. Backup tool: why not an AWS service
**Decision:** Use an open-source tool on my server (first rclone, now restic) instead of an AWS backup service.

**Why:** I checked the AWS options first:
- `aws s3 sync` copies files, but it does not encrypt them on my side. With server-side encryption, AWS can still read my data.
- AWS Backup protects AWS resources and, on-premises, only VMware or Hyper-V. My server runs Proxmox.
- Storage Gateway and DataSync need an extra VM running at home and charge per GB. That is too much for a homelab or a small office.

An open-source tool is free, encrypts before uploading, needs no extra VM and works with any S3-compatible storage, so the template is useful even for people who do not use AWS.

**Trade-offs:** I have to install and maintain the tool myself, and there is no AWS console to manage the backups.

## 7. Incremental, deduplicated backups with restic (instead of rclone sync)
**Decision:** Change from `rclone sync` to restic.

**Why:** I almost made a big mistake. My first plan was to upload the full Proxmox backups (one big compressed file per container) every day. Every file is new each day, and S3 versioning keeps the old versions for 90 days. So 10 GB of data would become about 600 GB in S3. Even with a weekly copy, 100 GB would become 1.3 TB. That makes no sense.

restic splits files into small pieces and only uploads the pieces that changed. It also compresses and encrypts everything, and it manages the history itself (7 daily, 4 weekly, 6 monthly snapshots). To make this work, Proxmox writes a second daily backup without compression, because a compressed file changes completely even if only 1 KB inside changes.

First upload: 9.9 GB on disk became 5.4 GB in S3.

**Alternatives considered:**
- Weekly full copies: cheaper, but they still multiply the size and the cloud copy could be 7 days old.
- Only upload application data and a monthly full image: very cheap, but more custom scripts.
- Proxmox Backup Server: also deduplicates, but it needs another server or VM. It is on the roadmap.

**Trade-offs:** The restic password is now critical: without it nothing can be restored (it is in my password manager). Restic reads data for `prune` and `check`, and in Glacier IR every GB read costs money. I am still testing this setup and will check the real cost after a few weeks.

## 8. Keep Glacier IR and 90-day versioning with restic
**Decision:** Keep Glacier Instant Retrieval as the storage class and keep S3 versioning (noncurrent versions expire after 90 days), now that the backup uses restic.

**Why:** After moving to restic I thought I had the same problem as with rclone: versioning and the 90-day minimum of Glacier IR apply to every object, also to restic's small pieces. I checked it with numbers and it is not the same:
- restic never overwrites a file in the bucket. Every day it only uploads the new pieces.
- An old version only appears when `prune` deletes a piece that no snapshot uses anymore.
- So versioning keeps 90 days of *changes*, not 90 full copies. If 500 MB change every day, the old versions take about 45 GB, not 600 GB.

With eu-south-2 prices (December 2026), my homelab costs around $0.20/month. A small business with 500 GB and 5 GB of changes per day would pay around $5.50/month.

**Alternatives considered:**
- S3 Standard or Standard-IA: no 90-day minimum, but storage is 2.5–4.6 times more expensive. It costs more in total.
- Removing versioning: almost no savings, because Glacier IR charges 90 days anyway for anything deleted earlier, and I would lose the protection against ransomware (decision 4).
- Backblaze B2 ($6.95/TB, no minimums, free egress up to 3x the stored data): a bit more expensive to store, but much cheaper to restore. Wasabi charges a 1 TB minimum, too much for a homelab. A Hetzner Storage Box has a flat price. Because restic works with any S3-compatible storage, they are real alternatives, and the cost simulator compares them.

**Trade-offs:** A full restore from AWS is not free: $0.03/GB to read from Glacier IR, plus data transfer out after the first 100 GB per month. For 650 GB that is around $70 once. I accept it because the cloud copy is the last option (decision 1). The real cost depends on how much changes every day, so I check the "Added to the repository" line in the daily email and Cost Explorer after the first weeks.
